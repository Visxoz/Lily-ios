import SwiftUI
import YTMCore

/// SponsorBlock's kinds of part, each skipped or not, and its credit
struct SkipSegmentRows: View {
    @Environment(AppModel.self) private var app
    private static let site = URL(string: "https://sponsor.ajay.app")

    var body: some View {
        SettingSection(title: "SponsorBlock") {
            ForEach(SegmentCategory.allCases, id: \.self) { category in
                ToggleRow(label: category.title, detail: category.detail, keywords: "SponsorBlock skip", isOn: isOn(category))
            }
            SettingRow(label: "Parts from SponsorBlock", detail: "Its volunteers mark them, shared under CC BY-NC-SA 4.0. Only the start of a scrambled form of the video's ID is sent.") {
                if let site = Self.site {
                    Link(destination: site) { PillLabel(title: "Visit", small: true) }
                }
            }
        }
    }

    private func isOn(_ category: SegmentCategory) -> Binding<Bool> {
        let settings = app.settings
        return Binding {
            settings.value.skipSegments.contains(category)
        } set: { on in
            if on { settings.value.skipSegments.insert(category) } else { settings.value.skipSegments.remove(category) }
        }
    }
}

extension SegmentCategory {
    fileprivate var title: LocalizedStringResource {
        switch self {
        case .musicOfftopic: "Non-music parts"
        case .sponsor: "Sponsors"
        case .selfpromo: "Self-promotion"
        case .interaction: "Interaction reminders"
        case .intro: "Intros"
        case .outro: "Outros"
        }
    }

    fileprivate var detail: LocalizedStringResource {
        switch self {
        case .musicOfftopic: "Skips talking, skits and other parts of music videos that aren't the song."
        case .sponsor: "Paid promotions in podcast episodes."
        case .selfpromo: "Plugs for the host's own merchandise, channels or memberships in episodes."
        case .interaction: "Asks to like, subscribe or follow in episodes."
        case .intro: "Opening animations and title cards in episodes."
        case .outro: "End cards and credits in episodes."
        }
    }

    /// Beneath the scrubber while it plays
    var name: LocalizedStringResource {
        switch self {
        case .musicOfftopic: "Non-music part"
        case .sponsor: "Sponsor"
        case .selfpromo: "Self-promotion"
        case .interaction: "Interaction reminder"
        case .intro: "Intro"
        case .outro: "Outro"
        }
    }

    var skippedMessage: LocalizedStringResource {
        switch self {
        case .musicOfftopic: "Skipped non-music part"
        case .sponsor: "Skipped sponsor"
        case .selfpromo: "Skipped self-promotion"
        case .interaction: "Skipped interaction reminder"
        case .intro: "Skipped intro"
        case .outro: "Skipped outro"
        }
    }
}
