import SwiftUI
import YTMCore

/// The picked lines on a card, as a video lit as sung or a still image
struct LyricShareSheet: View {
    let shared: LyricShare

    @Environment(\.dismiss) private var dismiss
    @Environment(\.isBackgrounded) private var isBackgrounded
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
            // The preview takes what the controls leave, so no screen has a gap
            VStack(spacing: 14) {
                preview
                    .padding(.bottom, 4)
                if shared.clip != nil || shared.look != nil { row {
                    // Unsynced lyrics have no timing to light
                    if shared.clip != nil {
                        ChoicePills(choices: SettingChoices(LyricFormat.allCases.map { ($0, $0.title) }), selection: $choice.format)
                    }
                } trailing: {
                    // No artwork leaves nothing to style, and Frost only where the blur was made
                    if let look = shared.look {
                        HStack(spacing: 0) {
                            ForEach(LyricStyle.allCases.filter { $0 != .frost || look.frosted != nil }, id: \.self) { swatch($0, look: look) }
                        }
                    }
                } }
                row {
                    ChoicePills(choices: SettingChoices(LyricShape.allCases.map { ($0, $0.title) }), selection: $choice.shape)
                } trailing: {
                    Toggle(isOn: $choice.showsName) {
                        Text("Show Lily name")
                            .scaledFont(15, weight: .semibold)
                            .foregroundStyle(theme.text)
                    }
                }
                HStack(spacing: 12) {
                    ActionPill(icon: saved == choice ? .check : .download, title: saveTitle, compact: true, busy: work == .saving) { run(.saving) }
                    ActionPill(icon: .share, title: "Share", primary: true, wide: true, busy: work == .sharing) { run(.sharing) }
                }
                .disabled(task != nil)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            // Over the content, as Now Playing's own toast sits under this sheet, lifted clear of the buttons
            .overlay(alignment: .bottom) { ToastView().padding(.bottom, 64) }
            .sheetChrome("Share lyrics", dismiss: dismiss, theme: theme)
        }
        .onDisappear { task?.cancel() }
    }

    /// Side by side where they fit, else stacked, so the Duo's narrow screens cut nothing
    private func row(@ViewBuilder _ leading: () -> some View, @ViewBuilder trailing: () -> some View) -> some View {
        let leading = leading(), trailing = trailing()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                leading.fixedSize()
                Spacer(minLength: 0)
                trailing.fixedSize()
            }
            VStack(alignment: .leading, spacing: 10) {
                leading
                trailing
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func swatch(_ style: LyricStyle, look: LyricShare.Look) -> some View {
        let picked = choice.style == style
        return Button { choice.style = style } label: {
            LyricCard.background(style, look: look)
                .frame(width: 30, height: 30)
                .clipShape(Circle())
                .padding(3)
                .overlay { Circle().strokeBorder(picked ? theme.text : theme.divider, lineWidth: 2) }
                .animation(Theme.fast, value: picked)
                // The tap target Apple asks for, round a smaller swatch
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(PressScale(scale: 0.92))
        .accessibilityLabel(Text(plain: style.title))
        .accessibilityAddTraits(picked ? .isSelected : [])
    }

    /// Drawn as the video is, the still parts once and only the lines each frame, held still while exporting
    private var preview: some View {
        Group {
            if choice.format == .video, let clip = shared.clip {
                ZStack {
                    card(layer: .still)
                    TimelineView(.animation(minimumInterval: 1 / Double(LyricVideo.fps), paused: task != nil || sharing || isBackgrounded)) { context in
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
