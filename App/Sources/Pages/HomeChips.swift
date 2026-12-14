import SwiftUI
import YTMCore

/// Home's mood chips after All, which swap the feed in place, none signed out or before Home first lists them
struct HomeChips: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let chips = app.homeChips
        if app.isSignedIn, app.settings.value.showsHomeChips, !chips.isEmpty {
            PillGroup(
                titles: ["All"] + chips.map { "\($0.title)" },
                selection: Binding {
                    HomeChip.picked(app.homeMood, in: chips)
                } set: {
                    app.homeMood = HomeChip.mood(picking: $0, from: app.homeMood, in: chips)
                }
            )
            .padding(.horizontal, Metrics.pagePadding)
            .padding(.vertical, 8)
        }
    }
}
