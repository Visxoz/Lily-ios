import SwiftUI
import YTMCore

struct IconView: View {
    let icon: Icon
    var size: CGFloat = 24
    let colour: Color

    var body: some View {
        IconShape(icon: icon)
            .fill(colour)
            .frame(width: size, height: size)
    }
}

extension SensoryFeedback {
    /// Play, pause and shuffle-play; firmer than a skip.
    static let play = SensoryFeedback.impact(weight: .medium)
    static let skip = SensoryFeedback.impact(weight: .light)
}

extension View {
    /// `sensoryFeedback`, silent while haptics are off in Settings
    func haptic(_ feedback: SensoryFeedback?, trigger: some Equatable) -> some View {
        modifier(Haptic(feedback: feedback, trigger: trigger))
    }
}

private struct Haptic<Trigger: Equatable>: ViewModifier {
    let feedback: SensoryFeedback?
    let trigger: Trigger

    @Environment(AppModel.self) private var app

    /// Read as it plays, not in `body`, so settings changes don't redraw this
    func body(content: Content) -> some View {
        content.sensoryFeedback(trigger: trigger) { _, _ in app.settings.value.haptics ? feedback : nil }
    }
}

/// A button that plays `feedback` with each tap, or none when nil.
struct FeedbackButton<Label: View>: View {
    let feedback: SensoryFeedback?
    let action: () -> Void
    @ViewBuilder let label: Label

    @State private var taps = 0

    var body: some View {
        Button {
            if feedback != nil { taps += 1 }
            action()
        } label: {
            label
        }
        .haptic(feedback, trigger: taps)
    }
}

struct IconButton: View {
    let icon: Icon
    var size: CGFloat = 32
    var iconSize: CGFloat = 18
    var active = false
    var colour: Color?
    var number: Int?
    var feedback: SensoryFeedback?
    let action: () -> Void

    var body: some View {
        FeedbackButton(feedback: feedback, action: action) {
            IconLabel(icon: icon, size: size, iconSize: iconSize, active: active, colour: colour, number: number)
        }
        .buttonStyle(.icon)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// `IconButton`'s look, for menus and system controls that take the tap.
struct IconLabel: View {
    let icon: Icon
    var size: CGFloat = 32
    var iconSize: CGFloat = 18
    var active = false
    /// The theme's secondary text when nil.
    var colour: Color?
    /// Drawn in the ring of replay and forward
    var number: Int?

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        ZStack {
            IconView(icon: icon, size: iconSize, colour: iconColour)
            if let number {
                // The ring's centre sits a 24th below the icon's
                Text(number, format: .number)
                    .font(.system(size: iconSize * 0.28, weight: .bold))
                    .foregroundStyle(iconColour)
                    .offset(y: iconSize / 24)
            }
            if active {
                Circle()
                    .fill(theme.accent)
                    .frame(width: 4, height: 4)
                    .offset(y: iconSize / 2 + 4)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
    }

    private var iconColour: Color {
        if !isEnabled { return theme.ink.opacity(0.25) }
        return active ? theme.accent : colour ?? theme.textSecondary
    }
}

struct PlayButton: View {
    var size: CGFloat = 56
    var playing = false
    var colour: Color?
    var iconColour: Color?
    /// Liquid glass with the icon in the accent, for over artwork
    var glass = false
    var feedback: SensoryFeedback? = .play
    let action: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        FeedbackButton(feedback: feedback, action: action) {
            Group {
                if glass {
                    Circle().fill(.clear).glassEffect(.regular.interactive(), in: Circle())
                } else {
                    Circle().fill(colour ?? theme.accent).shadow(color: theme.shadow, radius: 6, y: 4)
                }
            }
            .overlay {
                IconView(
                    icon: playing ? .pause : .play, size: size * 0.48,
                    colour: iconColour ?? (glass ? theme.accent : theme.onColour)
                )
            }
            .frame(width: size, height: size)
        }
        .buttonStyle(PressScale(scale: 0.95))
        .accessibilityLabel(playing ? "Pause" : "Play")
    }
}

/// A page header's labelled button: the accent for the main action, a tonal wash for the rest.
struct ActionPill: View {
    let icon: Icon
    let title: LocalizedStringResource
    var primary = false
    /// The icon alone, in a circle
    var compact = false
    /// Stretched across the row, for a sheet's main action
    var wide = false
    /// A spinner in the icon's place while the work runs
    var busy = false
    let action: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        // The accent stays readable as text in every look, so it stands out without a solid fill.
        let foreground = primary ? theme.accent : theme.text
        FeedbackButton(feedback: .play, action: action) {
            HStack(spacing: 8) {
                if busy {
                    ProgressView().tint(foreground).frame(width: 22, height: 22)
                } else {
                    IconView(icon: icon, size: 22, colour: foreground)
                }
                if !compact {
                    Text(plain: title)
                        .scaledFont(15, weight: .bold)
                        .foregroundStyle(foreground)
                        .lineLimit(1)
                        .fixedSize()
                }
            }
            .padding(.leading, compact ? 0 : 16)
            .padding(.trailing, compact ? 0 : 20)
            .frame(width: compact ? 48 : nil, height: 48)
            .frame(maxWidth: wide ? .infinity : nil)
            .background {
                Capsule().fill(primary ? theme.accent.opacity(0.18) : theme.hover)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(PressScale(scale: 0.96))
        .accessibilityLabel(Text(plain: title))
    }
}

struct PillButton: View {
    let title: LocalizedStringResource
    var primary = false
    var small = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            PillLabel(title: title, primary: primary, small: small)
        }
        .buttonStyle(PressScale(scale: 0.96))
    }
}

struct PillLink: View {
    let title: LocalizedStringResource
    let page: SettingsPage

    var body: some View {
        NavigationLink(value: page) {
            PillLabel(title: title, small: true)
        }
        .buttonStyle(PressScale(scale: 0.96))
    }
}

/// A `PillButton`'s look, for links and menus that open something rather than act.
struct PillLabel: View {
    let title: LocalizedStringResource
    var primary = false
    var small = false

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Text(plain: title)
            .scaledFont(small ? 13 : 14, weight: .bold)
            .foregroundStyle(primary ? theme.textInverse : theme.text)
            // A pill is one line: a row squeezes its description instead.
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, small ? 16 : 24)
            .frame(height: small ? 32 : 40)
            .background {
                if primary {
                    Capsule().fill(theme.text)
                } else {
                    Capsule().strokeBorder(theme.ink.opacity(0.44), lineWidth: 1)
                }
            }
            .contentShape(Capsule())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

struct Pill: View {
    let title: LocalizedStringResource
    var icon: Icon?
    let active: Bool
    var compact = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ChipLabel(title: title, icon: icon, active: active, compact: compact)
        }
        .buttonStyle(PressScale(scale: 0.96))
        .accessibilityAddTraits(active ? .isSelected : [])
        .animation(Theme.fast, value: active)
    }
}

/// `Pill`'s look, for menus that take the tap
struct ChipLabel: View {
    let title: LocalizedStringResource
    var icon: Icon?
    var active = false
    var compact = false

    @Environment(\.theme) private var theme
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        HStack(spacing: 6) {
            if let icon { IconView(icon: icon, size: 16, colour: active ? theme.textInverse : theme.accent) }
            Text(plain: title)
                .scaledFont(compact ? 13 : 14, weight: .semibold)
                .foregroundStyle(active ? theme.textInverse : theme.text)
                .lineLimit(1)
        }
        .padding(.horizontal, compact ? 10 : 14)
        .frame(height: 32)
        .background(Capsule().fill(active ? theme.text : theme.hover))
        .contentShape(Capsule())
        .opacity(isEnabled ? 1 : 0.4)
    }
}

struct PillGroup: View {
    let titles: [LocalizedStringResource]
    @Binding var selection: Int

    /// Tighter pills only when the row won't fit, and scrolling only when even those won't, so no title is cut
    /// short.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            pills(compact: false)
            pills(compact: true)
            // Unclipped, so the row runs on to the screen's edge, and kept on the pill chosen.
            ScrollViewReader { scroller in
                ScrollView(.horizontal, showsIndicators: false) {
                    pills(compact: true)
                }
                .scrollClipDisabled()
                .onAppear { scroller.scrollTo(selection) }
                .onChange(of: selection) { withAnimation(Theme.fast) { scroller.scrollTo(selection) } }
            }
        }
    }

    private func pills(compact: Bool) -> some View {
        HStack(spacing: compact ? 4 : 6) {
            ForEach(titles.indices, id: \.self) { index in
                Pill(title: titles[index], active: selection == index, compact: compact) { selection = index }
            }
        }
    }
}

/// A compact sheet error with a retry pill, without PageStatus's Go to downloads
struct RetryStatus: View {
    let error: any Error
    let retry: () -> Void

    @Environment(\.theme) private var theme

    var body: some View {
        VStack(spacing: 20) {
            Text(sentence(for: error))
                .scaledFont(15)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
            PillButton(title: "Try again", primary: true, action: retry)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PressScale: ButtonStyle {
    var scale: CGFloat
    var animation = Theme.fast

    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        let scaled = configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(animation, value: configuration.isPressed)
        // An iPad pointer's lift, skipped on iPhone so no pointer interaction sits on every row
        if Fold.isPad {
            scaled.hoverEffect()
        } else {
            scaled
        }
    }
}

extension ButtonStyle where Self == PressScale {
    /// A bare icon's quick press
    static var icon: PressScale { PressScale(scale: 0.88, animation: .easeOut(duration: 0.09)) }
}

struct RowPress: ButtonStyle {
    @ViewBuilder func makeBody(configuration: Configuration) -> some View {
        if Fold.isPad {
            PadRowPressBody(configuration: configuration)
        } else {
            PhoneRowPressBody(configuration: configuration)
        }
    }

    /// Skips hover tracking on iPhone so scrolling rows carry no hover recogniser
    private struct PhoneRowPressBody: View {
        let configuration: Configuration
        @Environment(\.theme) private var theme

        var body: some View {
            configuration.label
                .background {
                    if configuration.isPressed {
                        RoundedRectangle(cornerRadius: 6).fill(theme.hover)
                    }
                }
                .animation(Theme.fast, value: configuration.isPressed)
        }
    }

    private struct PadRowPressBody: View {
        let configuration: Configuration
        @Environment(\.theme) private var theme
        /// Under an iPad's pointer, as the desktop's rows light on hover
        @State private var hovered = false

        var body: some View {
            let lit = configuration.isPressed || hovered
            configuration.label
                .background {
                    if lit {
                        RoundedRectangle(cornerRadius: 6).fill(theme.hover)
                    }
                }
                .animation(Theme.fast, value: lit)
                .onHover { hovered = $0 }
        }
    }
}
