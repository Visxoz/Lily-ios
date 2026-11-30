import SwiftUI

extension Text {
    /// `Text(resource)` reads Markdown in names, this doesn't
    init(plain resource: LocalizedStringResource) {
        self.init(String(localized: resource))
    }

    /// No literal, so no format only key
    init(joining parts: [Text]) {
        var joined = LocalizedStringKey.StringInterpolation(literalCapacity: 0, interpolationCount: parts.count)
        for part in parts { joined.appendInterpolation(part) }
        self.init(LocalizedStringKey(stringInterpolation: joined))
    }
}
