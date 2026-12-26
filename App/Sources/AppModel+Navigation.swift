import SwiftUI
import YTMCore

extension AppModel {
    /// Each tab's own stack of pages, observed apart so a push redraws one.
    func navigation(for tab: AppTab) -> TabNavigation {
        switch tab {
        case .home: home
        case .explore: explore
        case .library: library
        case .history: played
        case .search: search
        }
    }

    /// Home tapped again at its root leaves a mood for Home's own feed, as Windows' Home button does
    func reselectedHome() {
        if home.routes.isEmpty, homeMood != nil { homeMood = nil }
    }

    /// Pushes `route` on the tab in view, closing whatever is presented.
    func open(_ route: Route) {
        if sheet != nil { sheet = nil }
        let stack = navigation(for: tab)
        // Already on top: pushing again would only stack a copy.
        guard stack.routes.last != route else { return }
        stack.routes.append(route)
    }
}
