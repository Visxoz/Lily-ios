import SwiftUI

extension AppTab {
    /// The tabs in the bar's capsule, Search having a circle of its own
    static let pages: [AppTab] = [.home, .explore, .library, .history]

    var title: LocalizedStringResource {
        switch self {
        case .home: "Home"
        case .explore: "Explore"
        case .library: "Library"
        case .history: "History"
        case .search: "Search"
        }
    }

    func icon(selected: Bool) -> Icon {
        switch self {
        case .home: selected ? .home : .homeOutline
        case .explore: .explore
        case .library: .library
        case .history: .history
        case .search: .search
        }
    }
}

/// The app's own, as the system's minimises only on scrolling down, shrunk to the tab in view, or the one Search
/// came from, and Search either side of the mini player while a page scrolls
struct TabBar: View {
    static let height: CGFloat = 56
    static let compactSize: CGFloat = 48
    static let margin: CGFloat = 20
    static let spacing: CGFloat = 10
    private static let pillInset: CGFloat = 4
    private static let railWidth: CGFloat = 88
    private static let railItem: CGFloat = 60

    private static func pillWidth(in barWidth: CGFloat) -> CGFloat {
        max(compactSize, barWidth - height - spacing)
    }

    /// Measured from the leading edge shared with the mini player
    static func firstTabCentre(in barWidth: CGFloat) -> CGFloat {
        let itemWidth = (pillWidth(in: barWidth) - 2 * pillInset) / CGFloat(AppTab.pages.count)
        return pillInset + itemWidth / 2
    }

    /// The tab in view, as each tab has its own bar
    let tab: AppTab
    /// Down an iPad's leading edge, under the thumb that holds it, and never shrunk
    var rail = false

    @Environment(AppModel.self) private var app
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var glass
    /// Concrete width for the floating bar so the tab pill interpolates cleanly instead of snapping to infinity
    @State private var barWidth: CGFloat = 0

    var body: some View {
        if rail {
            VStack(spacing: 6) {
                // Scrolls only in a window too short for them all
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(AppTab.allCases, id: \.self) { item($0).frame(height: Self.railItem) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.hidden)
                AccountButton(inline: true)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .padding(.vertical, 12)
            .frame(width: Self.railWidth)
            .dynamicTypeSize(...DynamicTypeSize.large)
            .background { theme.panel.ignoresSafeArea() }
            // One group read after the page, as the bar below it was, and a side column has no need to dodge the keyboard
            .accessibilityElement(children: .contain)
            .accessibilitySortPriority(-1)
            .ignoresSafeArea(.keyboard, edges: .bottom)
        } else if Self.shown(on: tab, in: app) {
            let compact = app.navigation(for: tab).compact
            let expandedWidth = barWidth > 0 ? Self.pillWidth(in: barWidth) : nil
            let pillWidth = compact ? Self.compactSize : expandedWidth
            let pillHeight = compact ? Self.compactSize : Self.height
            let searchSize = compact ? Self.compactSize : Self.height
            GlassEffectContainer(spacing: Self.spacing) {
                HStack(spacing: Self.spacing) {
                    tabPill(expandedWidth: expandedWidth, width: pillWidth, height: pillHeight, compact: compact)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    iconButton(.search, size: searchSize) { select(.search) }
                        .glassEffect(.regular.interactive(), in: Circle())
                        .glassEffectID("search", in: glass)
                }
            }
            .buttonStyle(.plain)
            .frame(height: Self.height)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { barWidth = $0 }
            .padding(.horizontal, Self.margin)
            .dynamicTypeSize(...DynamicTypeSize.large)
        }
    }

    /// One persistent capsule that morphs smoothly between the compact circle and the full 4-tab bar
    private func tabPill(expandedWidth: CGFloat?, width: CGFloat?, height: CGFloat, compact: Bool) -> some View {
        let page = tab == .search ? app.searchedFrom : tab
        return ZStack(alignment: .leading) {
            // Kept at its full expanded width inside the clip mask so labels never squish or truncate mid-morph
            HStack(spacing: 0) {
                ForEach(AppTab.pages, id: \.self) { item($0) }
            }
            .padding(Self.pillInset)
            .frame(width: expandedWidth, height: Self.height)
            .frame(maxWidth: expandedWidth == nil ? .infinity : nil)
            .opacity(compact ? 0 : 1)
            .scaleEffect(compact ? 0.92 : 1, anchor: .leading)
            .allowsHitTesting(!compact)
            .accessibilityHidden(compact)

            // A tap mid-scroll stops it, so this opens the bar a moment sooner, on Search it goes back
            iconButton(page, size: Self.compactSize) {
                if page == tab {
                    app.navigation(for: tab).setCompact(false, reduceMotion: reduceMotion)
                } else {
                    select(page)
                }
            }
            .opacity(compact ? 1 : 0)
            .scaleEffect(compact ? 1 : 0.72)
            .allowsHitTesting(compact)
            .accessibilityHidden(!compact)
        }
        .frame(width: width, height: height, alignment: .leading)
        .clipShape(Capsule())
        .contentShape(Capsule())
        .glassEffect(.regular.interactive(), in: Capsule())
        .glassEffectID("tabs", in: glass)
    }

    private func iconButton(_ page: AppTab, size: CGFloat, action: @escaping () -> Void) -> some View {
        let selected = page == tab
        return Button(action: action) {
            IconView(icon: page.icon(selected: selected), colour: selected ? theme.accent : theme.text)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .accessibilityLabel(Text(plain: page.title))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func item(_ page: AppTab) -> some View {
        let selected = page == tab
        let colour = selected ? theme.accent : theme.text
        return Button { select(page) } label: {
            let content = VStack(spacing: 2) {
                IconView(icon: page.icon(selected: selected), colour: colour)
                Text(plain: page.title)
                    .scaledFont(10, weight: .semibold)
                    .foregroundStyle(colour)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if rail {
                content
                    .background {
                        if selected { RoundedRectangle(cornerRadius: 16).fill(theme.ink.opacity(0.1)) }
                    }
                    .contentShape(.rect(cornerRadius: 16))
            } else {
                content
                    .background {
                        if selected { Capsule().fill(theme.ink.opacity(0.1)) }
                    }
                    .contentShape(Capsule())
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// A second tap goes back to the tab's first page, as the system's bar does
    private func select(_ target: AppTab) {
        if target == tab {
            let navigation = app.navigation(for: target)
            // At Search's root a second tap focuses the field instead
            if target == .search, navigation.routes.isEmpty { app.requestedSearch = "" }
            if target == .home { app.reselectedHome() }
            if !navigation.routes.isEmpty { navigation.routes.removeAll() }
        } else if app.tab != target {
            app.tab = target
        }
    }

    /// An iPad's regular width, where the bar would sit mid-screen out of either thumb's reach, never a phone's, the
    /// Duo's wide inner display included
    static func isRail(_ sizeClass: UserInterfaceSizeClass?) -> Bool {
        sizeClass == .regular && Fold.isPad
    }

    /// Not the Duo's, which keeps the system's column, nor over the keyboard
    static func shown(on tab: AppTab, in app: AppModel) -> Bool {
        !app.hasHinge && !(tab == .search && app.searchKeyboardUp)
    }
}
