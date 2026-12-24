import SwiftUI
import YTMCore

/// Where a long page has got to, apart from the page so a scroll redraws only the thumb
@Observable final class ScrollerState {
    /// From nought at the top to one at the end
    var progress = 0.0
    var moving = false
    /// The offset the page scrolls through, read only by a drag
    @ObservationIgnored var range: CGFloat = 0
    /// The top inset, as offsets start that far below nought
    @ObservationIgnored var top: CGFloat = 0
    /// The thumb is held, so most rows are only flown past
    @ObservationIgnored var dragging = false
}

extension EnvironmentValues {
    @Entry var scroller: ScrollerState?
}

extension Page {
    /// Rows past which a list wants the thumb
    private static let longList = 60

    /// Holds a long song list or grid once loaded whole, never on Library itself as its whole lists have pages of their own
    func wantsFastScroller(on route: Route) -> Bool {
        guard route != .library, more == nil else { return false }
        return sections.contains { section in
            switch section {
            case .tracks(let shown): shown.tracks.count > Self.longList
            case .cards(let shown): shown.layout == .grid && shown.cards.count > Self.longList
            }
        }
    }
}

/// A thumb down the trailing edge to drag through a long list, naming the letter reached when it runs A to Z
struct FastScroller: ViewModifier {
    @Binding var position: ScrollPosition
    let enabled: Bool
    let letter: (Double) -> String?

    @State private var state = ScrollerState()

    private nonisolated struct Reach: Equatable {
        static let disabled = Reach(progress: 0, range: 0, top: 0)

        let progress: Double
        let range: CGFloat
        let top: CGFloat
    }

    func body(content: Content) -> some View {
        content
            .environment(\.scroller, state)
            .scrollIndicators(enabled ? .hidden : .automatic)
            .onScrollGeometryChange(for: Reach.self) { geometry in
                // Held at a constant sentinel without a thumb, so scrolls and inset shifts write nothing
                guard enabled else { return .disabled }
                let insets = geometry.contentInsets
                let range = geometry.contentSize.height + insets.top + insets.bottom - geometry.containerSize.height
                guard range > 0 else { return Reach(progress: 0, range: 0, top: insets.top) }
                let progress = min(1, max(0, (geometry.contentOffset.y + insets.top) / range))
                return Reach(progress: progress, range: range, top: insets.top)
            } action: { _, reach in
                state.progress = reach.progress
                state.range = reach.range
                state.top = reach.top
            }
            .onScrollPhaseChange { _, phase in
                if enabled {
                    state.moving = phase.isScrolling
                } else if state.moving {
                    state.moving = false
                }
            }
            .overlay(alignment: .trailing) {
                if enabled {
                    ScrollerThumb(state: state, letter: letter) { fraction in
                        // The top by its edge, as an offset of nought may sit under the bar
                        switch fraction {
                        case 0: position.scrollTo(edge: .top)
                        case 1: position.scrollTo(edge: .bottom)
                        default: position.scrollTo(y: fraction * state.range - state.top)
                        }
                    }
                }
            }
    }
}

private struct ScrollerThumb: View {
    let state: ScrollerState
    let letter: (Double) -> String?
    let scroll: (Double) -> Void

    @Environment(\.theme) private var theme
    @State private var height: CGFloat = 0
    /// Where a drag began and where it holds the thumb now, cleared however the drag ends
    @GestureState private var drag: (start: Double, at: Double)?
    /// Stays a moment after the page stops
    @State private var lingers = false

    /// Narrow, so the rows' own buttons beside it stay in reach
    private static let size = CGSize(width: 28, height: 64)

    var body: some View {
        let moving = state.moving || drag != nil
        let shown = moving || lingers
        let reached = drag.flatMap { letter($0.at) }
        Color.clear
            .frame(width: Self.size.width)
            .frame(maxHeight: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .overlay(alignment: .top) {
                thumb(letter: reached)
                    .offset(y: max(0, height - Self.size.height) * (drag?.at ?? state.progress))
            }
            .opacity(shown ? 1 : 0)
            .allowsHitTesting(shown)
            .animation(Theme.fast, value: shown)
            .task(id: moving) {
                if moving { lingers = true }
                // No timer when it never showed, as on arrival
                guard !moving, lingers, (try? await Task.sleep(for: .seconds(1.5))) != nil else { return }
                lingers = false
            }
            .onChange(of: drag != nil) { state.dragging = $1 }
            .onDisappear { state.dragging = false }
            .haptic(reached == nil ? nil : .selection, trigger: reached)
            // VoiceOver scrolls by page already
            .accessibilityHidden(true)
    }

    private func thumb(letter: String?) -> some View {
        Capsule()
            .fill(drag == nil ? theme.textSecondary : theme.accent)
            .frame(width: drag == nil ? 5 : 8, height: 44)
            .padding(.trailing, 3)
            .frame(width: Self.size.width, height: Self.size.height, alignment: .trailing)
            .contentShape(Rectangle())
            .overlay(alignment: .trailing) {
                if let letter {
                    Text(letter)
                        .scaledFont(28, weight: .bold)
                        .foregroundStyle(theme.text)
                        .minimumScaleFactor(0.5)
                        .frame(width: 56, height: 56)
                        .glassEffect(.regular, in: Circle())
                        .offset(x: -Self.size.width - 8)
                        .allowsHitTesting(false)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($drag) { value, drag, _ in
                        let travel = height - Self.size.height
                        guard travel > 0 else { return }
                        let start = drag?.start ?? state.progress
                        let at = min(1, max(0, start + value.translation.height / travel))
                        drag = (start, at)
                        scroll(at)
                    }
            )
    }
}
