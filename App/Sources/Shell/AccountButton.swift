import SwiftUI
import YTMCore

struct AccountButton: View {
    /// Its tap area outside a toolbar, which sizes its own
    static let inlineEdge: CGFloat = 44

    /// Outside a toolbar, with its own glass
    var inline = false

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        if inline {
            button.glassEffect(.regular.interactive(), in: Circle())
        } else {
            button
        }
    }

    private var button: some View {
        let edge = inline ? Self.inlineEdge : nil
        return Button { app.sheet = .settings } label: {
            AccountPhoto(size: 36)
                // One layer, or a press dims the photo on its own and bares the placeholder under it
                .compositingGroup()
                .overlay(alignment: .topTrailing) {
                    if app.hasUpdate {
                        // Ringed, so it shows against the accent fill of a photo still loading.
                        Circle()
                            .fill(theme.accent)
                            .stroke(theme.panel, lineWidth: 1.5)
                            .frame(width: 9, height: 9)
                            .offset(x: 2, y: -2)
                    }
                }
                // Laid out smaller than drawn, or the toolbar pads its glass into a pill
                .frame(width: 26, height: 26)
                .frame(width: edge, height: edge)
                .contentShape(Circle())
        }
        .accessibilityLabel("Settings")
        .accessibilityValue(app.hasUpdate ? String(localized: "Update available") : "")
    }
}

struct AccountPhoto: View {
    let size: CGFloat
    /// Another signed-in login's, rather than the active account's
    var other: SignedInAccount?

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme

    var body: some View {
        let signedIn = other != nil || app.isSignedIn
        let photo = other != nil ? other?.account?.photo : app.account?.photo
        ZStack {
            Circle().fill(signedIn ? theme.accent : theme.ink.opacity(0.3))
            IconView(icon: .account, size: size * 0.69, colour: signedIn ? theme.onColour : theme.text)
            if signedIn, let photo {
                ArtworkImage(url: photo, edge: size, placeholder: false)
                    .clipShape(Circle())
            }
        }
        .frame(width: size, height: size)
    }
}
