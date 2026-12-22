import CoreImage.CIFilterBuiltins
import SwiftUI
import YTMCore
import YTMPlayback

extension Jam {
    var shareableInvite: JamInvite? {
        isHost && status == .connected && !locked ? invite : nil
    }
}

struct JamSharing: View {
    let invite: JamInvite
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isSceneCaptured) private var captured
    @State private var qr: CGImage?

    private var available: Bool {
        scenePhase == .active && !captured && app.player.jam?.shareableInvite == invite
    }

    var body: some View {
        ScrollView {
            if available {
                VStack(spacing: 32) {
                    ZStack {
                        if let qr {
                            Image(decorative: qr, scale: 1)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                        }
                    }
                    .frame(maxWidth: 240, minHeight: 240, maxHeight: 240)
                    .privacySensitive()
                    JamActions(secondary: "Copy link", primary: "Share invite") {
                        guard available else { return }
                        app.copyLink(invite.shareLink)
                    } perform: {
                        guard available else { return }
                        app.share(invite)
                    }
                }
                .frame(maxWidth: 440)
                .padding(24)
                .frame(maxWidth: .infinity)
            } else if captured {
                Text("Stop screen sharing or recording to show the invite.")
                    .foregroundStyle(theme.textSecondary)
                    .multilineTextAlignment(.center)
                    .padding(24)
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(theme.elevated)
        .navigationTitle("Invite")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: available ? invite : nil) {
            qr = nil
            guard available else { return }
            let image = await offMain { [invite] in
                let generator = CIFilter.qrCodeGenerator()
                generator.message = Data(invite.appLink.utf8)
                generator.correctionLevel = "M"
                guard let code = generator.outputImage else { return nil as CGImage? }
                // Leave four white modules clear on every side, including in dark mode
                let area = code.extent.insetBy(dx: -4, dy: -4)
                let padded = code.composited(over: CIImage(color: .white).cropped(to: area))
                return ArtworkColours.context.createCGImage(padded, from: area)
            }
            if !Task.isCancelled { qr = image }
        }
    }
}
