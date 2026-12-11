import SwiftUI

enum Fold {
    /// A regular width wider than tall, as iPhone Duo's inner display or a landscape iPad on iOS 27.1+, where the halves
    /// sit side by side. Not upright, where each half would be too short; older iPads just get the phone layouts.
    static func isSplit(_ sizeClass: UserInterfaceSizeClass?, isWide: Bool) -> Bool {
        guard #available(iOS 27.1, *) else { return false }
        return sizeClass == .regular && isWide
    }

    /// iPhone Duo half open and stood like a laptop: taller than wide, the top half upright and the bottom flat.
    nonisolated static func isStood(_ proxy: GeometryProxy) -> Bool {
        guard #available(iOS 27.1, *), proxy.size.height > proxy.size.width else { return false }
        return proxy.reservedRegions(kind: .division).contains { $0.isActive && $0.frame.width > $0.frame.height }
    }

    static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }
}
