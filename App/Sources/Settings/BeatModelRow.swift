import SwiftUI
import YTMCore

/// Own view, so download progress redraws this row alone
/// With Automix off it stays while there is a download to cancel or a model to remove
struct BeatModelRow: View {
    @Environment(AppModel.self) private var app
    @State private var confirming = false

    var body: some View {
        let player = app.player
        if app.settings.value.automix || player.beatModel != .absent {
            SettingRow(
                label: "Beat detection",
                detail: "Finds beats and bars with a neural network on this phone, for tighter blends. A one-time \(Formatting.fileSize(BeatModel.downloadBytes)) download."
            ) {
                switch player.beatModel {
                case .absent:
                    PillButton(title: "Download", small: true) { player.installBeatModel() }
                case .downloading(let fraction):
                    HStack(spacing: 12) {
                        ProgressView(value: fraction)
                            .frame(width: 44)
                            .accessibilityLabel("Downloading")
                        PillButton(title: "Cancel", small: true) { player.cancelBeatModelInstall() }
                    }
                case .installed:
                    PillButton(title: "Remove", small: true) { confirming = true }
                }
            }
            .confirmationDialog("Remove beat detection?", isPresented: $confirming, titleVisibility: .visible) {
                Button("Remove", role: .destructive) { player.removeBeatModel() }
            }
        }
    }
}
