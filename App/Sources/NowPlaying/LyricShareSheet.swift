import SwiftUI
import YTMCore

/// The picked lines on a card, as a video lit as sung or a still image
struct LyricShareSheet: View {
    let shared: LyricShare

    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @State private var choice: Choice
    /// The choice last saved, so Saved shows until another is picked
    @State private var saved: Choice?
    @State private var work: Work?
    @State private var task: Task<Void, Never>?
    /// iOS's share sheet is up over a video, so the preview sleeps behind it
    @State private var sharing = false
    @State private var opened = Date.now

    private struct Choice: Equatable {
        var format: LyricFormat
        var style = LyricStyle.glow
        var shape = LyricShape.card
        var showsName = true
    }

    private enum Work {
        case saving, sharing
    }

    init(shared: LyricShare) {
        self.shared = shared
        _choice = State(initialValue: Choice(format: shared.clip == nil ? .image : .video))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    preview
                        .containerRelativeFrame(.vertical) { height, _ in height * 0.55 }
                    // Unsynced lyrics have no timing to light, and no artwork leaves nothing to style
                    if shared.clip != nil {
                        ChoicePills(choices: LyricFormat.allCases.map { ($0, $0.title) }, selection: $choice.format)
                    }
                    if let look = shared.look {
                        // Frost only where the blur was made, else it's Glow again
                        let styles = LyricStyle.allCases.filter { $0 != .frost || look.frosted != nil }
                        ChoicePills(choices: styles.map { ($0, $0.title) }, selection: $choice.style)
                    }
                    ChoicePills(choices: LyricShape.allCases.map { ($0, $0.title) }, selection: $choice.shape)
                    ToggleRow(label: "Show Lily name", isOn: $choice.showsName)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .scrollBounceBehavior(.basedOnSize)
            // Over the content, as Now Playing's own toast sits under this sheet
            .overlay(alignment: .bottom) { ToastView() }
            // Pinned, so Save and Share never scroll off a small screen
            .safeAreaInset(edge: .bottom, spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    actions(compact: false)
                    actions(compact: true)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                .background(theme.menu)
                .disabled(task != nil)
            }
            .sheetChrome("Share lyrics", dismiss: dismiss, theme: theme)
        }
        .onDisappear { task?.cancel() }
    }

    /// Half the row each, so Save's changing title never moves Share
    private func actions(compact: Bool) -> some View {
        HStack(spacing: 12) {
            ActionPill(icon: saved == choice ? .check : .download, title: saveTitle, compact: compact, busy: work == .saving) { run(.saving) }
                .frame(maxWidth: .infinity)
            ActionPill(icon: .share, title: "Share", primary: true, compact: compact, busy: work == .sharing) { run(.sharing) }
                .frame(maxWidth: .infinity)
        }
    }

    /// Drawn as the video is, the still parts once and only the lines each frame, held still while exporting
    private var preview: some View {
        Group {
            if choice.format == .video, let clip = shared.clip {
                ZStack {
                    card(layer: .still)
                    TimelineView(.animation(minimumInterval: 1 / Double(LyricVideo.fps), paused: task != nil || sharing)) { context in
                        let played = context.date.timeIntervalSince(opened).truncatingRemainder(dividingBy: clip.upperBound - clip.lowerBound)
                        card(time: clip.lowerBound + played, layer: .lines)
                    }
                }
                // From the lead in each time it shows, as the file starts
                .onAppear { opened = .now }
            } else {
                card()
            }
        }
        .accessibilityElement(children: .combine)
        .fitted(choice.shape.size)
    }

    private var saveTitle: LocalizedStringResource {
        if work == .saving { return "Saving…" }
        return saved == choice ? "Saved" : "Save"
    }

    private func card(time: Double? = nil, layer: LyricCard.Layer = .whole) -> LyricCard {
        LyricCard(shared: shared, style: choice.style, shape: choice.shape, showsName: choice.showsName, time: time, layer: layer)
    }

    /// One at a time, cancelled if the sheet closes
    private func run(_ work: Work) {
        guard task == nil else { return }
        let choice = choice, card = card()
        self.work = work
        task = Task {
            do {
                if work == .saving {
                    try await app.saveToPhotos(card, as: choice.format)
                    saved = choice
                    // VoiceOver doesn't reread a focused button's new title
                    AccessibilityNotification.Announcement(String(localized: "Saved")).post()
                } else {
                    // Handed to iOS's share sheet, Lily itself sends nothing
                    try await app.share(card, as: choice.format) { sharing = false }
                    sharing = choice.format == .video
                }
            } catch {
                if !(error is CancellationError) { app.showToast("\(sentence(for: error))") }
            }
            self.work = nil
            task = nil
        }
    }
}
