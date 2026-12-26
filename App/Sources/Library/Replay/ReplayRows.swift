import SwiftUI
import YTMCore
import YTMPlayback

/// Own view, so opening the date sheet never recomputes the page
struct PeriodRow: View {
    let menu: ChoiceMenu<ReplayPeriod, PillLabel>
    let pick: (ReplayDays) -> Void

    @State private var picking = false

    var body: some View {
        // Stacked when a long translation at a large text size won't fit in a row
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { pills }
            VStack(alignment: .leading, spacing: 8) { pills }
        }
        .sheet(isPresented: $picking) { ReplayRangeSheet(pick: pick) }
    }

    @ViewBuilder private var pills: some View {
        menu
        PillButton(title: "Choose dates", small: true) { picking = true }
    }
}

/// Own view without theme observation so soundtrack accent changes never re-evaluate the presented story
struct ReplayStoryEntry: View {
    /// Precomputed off-main for the chosen year so opening Replay never stalls
    let story: ReplayYearStory?

    @State private var openSession: ReplayStory.Launch?

    var body: some View {
        Group {
            if let story {
                ReplayStoryCard(story: story) { openSession = ReplayStory.Launch(story: story, fallbackAccent: $0) }
            }
        }
        .fullScreenCover(item: $openSession) { ReplayStory(launch: $0) }
        // Closed should the story go
        .onChange(of: story == nil) { _, gone in if gone { openSession = nil } }
    }
}

/// Separate card view so theme changes redraw only the button behind the cover
private struct ReplayStoryCard: View {
    let story: ReplayYearStory
    let open: (RGB) -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        FeedbackButton(feedback: .play) { open(theme.accentBlend(1)) } label: {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        IconView(icon: .sparkle, size: 12, colour: theme.accent)
                        Text("Replay \(String(story.year))")
                            .scaledFont(11, weight: .bold).tracking(1.1).textCase(.uppercase).foregroundStyle(theme.accent)
                    }
                    Text("Play your Replay").scaledFont(17, weight: .bold).foregroundStyle(theme.text)
                    Group {
                        if story.totalMinutes > 0 {
                            Text("\(story.totalMinutes) minutes listened")
                        } else {
                            Text(verbatim: Formatting.plays(story.totalPlays))
                        }
                    }
                    .scaledFont(13).monospacedDigit().foregroundStyle(theme.textSecondary)
                }
                Spacer(minLength: 8)
                Circle()
                    .fill(theme.accent)
                    .frame(width: 40, height: 40)
                    .overlay { IconView(icon: .play, size: 18, colour: theme.onColour) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background { ZStack { shape.fill(theme.elevated); shape.fill(theme.accentGradient.opacity(0.14)) } }
            .overlay { shape.strokeBorder(theme.accent.opacity(0.28), lineWidth: 0.75) }
            .contentShape(shape)
        }
        .buttonStyle(PressScale(scale: 0.98))
        .accessibilityElement(children: .combine)
    }
}

/// Own view, so the dialog doesn't recompute the page
struct ClearRow: View {
    @Environment(AppModel.self) private var app
    @State private var confirming = false

    var body: some View {
        SettingRow(label: "Clear Replay", detail: "Replay is kept on this phone only.") {
            PillButton(title: "Clear", small: true) { confirming = true }
        }
        .padding(.horizontal, Metrics.pagePadding)
        .padding(.top, 40)
        .confirmationDialog("Clear Replay?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Clear", role: .destructive) { app.player.replay.clear() }
        } message: {
            Text("This can't be undone.")
        }
    }
}
