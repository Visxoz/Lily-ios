import SwiftUI
import YTMCore

struct AppIconRow: View {
    @Environment(AppModel.self) private var app
    @State private var current = AppIcon.lily

    private static let columns = [GridItem(.adaptive(minimum: AppIconButton.size, maximum: AppIconButton.size), spacing: 8)]

    var body: some View {
        if UIApplication.shared.supportsAlternateIcons {
            SettingRow(label: "App icon", detail: current.title, stacked: true) {
                LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 8) {
                    ForEach(AppIcon.allCases, id: \.self) { icon in
                        AppIconButton(icon: icon, active: icon == current) {
                            Task { await choose(icon) }
                        }
                    }
                }
            }
            .onAppear { current = Self.installed }
        }
    }

    private static var installed: AppIcon {
        UIApplication.shared.alternateIconName.flatMap(AppIcon.init(rawValue:)) ?? .lily
    }

    private func choose(_ icon: AppIcon) async {
        guard icon != current else { return }
        do {
            try await UIApplication.shared.setAlternateIconName(icon == .lily ? nil : icon.rawValue)
        } catch {
            app.showToast("Couldn't change the app icon: \(sentence(for: error))")
        }
        current = Self.installed
    }
}

/// Raw values name the app icons in Resources, also listed in the target's alternate app icon build setting
private nonisolated enum AppIcon: String, CaseIterable {
    case lily = "AppIcon"
    case midnight = "Midnight"
    case paper = "Paper"
    case sunset = "Sunset"
    case ocean = "Ocean"
    case forest = "Forest"

    var title: LocalizedStringResource {
        switch self {
        case .lily: "Lily"
        case .midnight: "Midnight"
        case .paper: "Paper"
        case .sunset: "Sunset"
        case .ocean: "Ocean"
        case .forest: "Forest"
        }
    }

    /// The icon's own colours, as an app can't load one to show it
    var background: LinearGradient {
        switch self {
        case .lily: Self.backdrop(0x17111d, 0x0b0a0f)
        case .midnight: Self.backdrop(0x1b2a66, 0x080c24)
        case .paper: Self.backdrop(0xffffff, 0xe6e6eb)
        case .sunset: Self.backdrop(0xff9a5a, 0xe23d74)
        case .ocean: Self.backdrop(0x2fbbd4, 0x1b52c4)
        case .forest: Self.backdrop(0x35a06c, 0x0e5743)
        }
    }

    var flower: LinearGradient {
        switch self {
        case .lily: Theme.lilyGradient
        case .midnight: Self.ink(0xe6edff, 0x8fa8ff)
        case .paper: Self.ink(0x48484c, 0x161618)
        case .sunset: Self.ink(0xfffaf2, 0xffe3c8)
        case .ocean: Self.ink(0xf4feff, 0xcde8ff)
        case .forest: Self.ink(0xf7ffec, 0xd0f0c2)
        }
    }

    private static func backdrop(_ top: UInt32, _ bottom: UInt32) -> LinearGradient {
        LinearGradient(colors: [Color(rgb: RGB(hex: top)), Color(rgb: RGB(hex: bottom))], startPoint: .top, endPoint: .bottom)
    }

    private static func ink(_ from: UInt32, _ to: UInt32) -> LinearGradient {
        Theme.iconGradient(Color(rgb: RGB(hex: from)), Color(rgb: RGB(hex: to)))
    }
}

private struct AppIconButton: View {
    let icon: AppIcon
    let active: Bool
    let action: () -> Void

    @Environment(\.theme) private var theme

    static let size: CGFloat = 48
    private static let art: CGFloat = 40

    var body: some View {
        Button(action: action) {
            LilyMark()
                .fill(icon.flower)
                .frame(width: Self.art, height: Self.art)
                .background(icon.background, in: .rect(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(theme.divider, lineWidth: 1))
                .frame(width: Self.size, height: Self.size)
                .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(active ? theme.text : .clear, lineWidth: 2))
                .contentShape(.rect)
        }
        .buttonStyle(PressScale(scale: 0.9))
        .animation(Theme.fast, value: active)
        .accessibilityLabel(Text(plain: icon.title))
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}
