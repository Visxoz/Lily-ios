import SwiftUI

/// A page's description folded to a few lines, the whole of it in a sheet
struct PageAbout: View {
    let text: String
    /// Under centred artwork
    let centred: Bool

    @Environment(\.theme) private var theme
    @State private var foldedHeight: CGFloat = 0
    @State private var wholeHeight: CGFloat = 0
    @State private var opened = false

    private static let lines = 3

    /// Only a description the fold cuts opens, so a short one isn't shown twice
    private var cut: Bool { wholeHeight > foldedHeight + 0.5 }

    var body: some View {
        // A plain label when nothing is cut, so VoiceOver reads no dimmed button
        // ZStack not Group, so the sheet stays up when a width change swaps the branch
        ZStack {
            if cut {
                Button { opened = true } label: { label.contentShape(Rectangle()) }
                    .buttonStyle(PressScale(scale: 0.98))
            } else {
                label
            }
        }
        .sheet(isPresented: $opened) {
            AboutSheet(text: text)
                .preferredColorScheme(theme.colorScheme)
                .cappedTypeSize()
        }
    }

    private var label: some View {
        let alignment: HorizontalAlignment = centred ? .center : .leading
        return VStack(alignment: alignment, spacing: 4) {
            Text(text)
                .foregroundStyle(theme.textSecondary)
                .lineLimit(Self.lines)
                .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { foldedHeight = $0 }
                // Laid out unfolded at the same width, to tell whether the fold cuts anything
                .background {
                    Text(text)
                        .fixedSize(horizontal: false, vertical: true)
                        .hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { wholeHeight = $0 }
                }
            if cut {
                Text("More").fontWeight(.bold).foregroundStyle(theme.text)
            }
        }
        .scaledFont(14)
        .multilineTextAlignment(centred ? .center : .leading)
    }
}

private struct AboutSheet: View {
    let text: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text)
                    .scaledFont(16)
                    .foregroundStyle(theme.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Metrics.pagePadding)
            }
            .sheetChrome("About", dismiss: dismiss, theme: theme)
        }
        .presentationDetents([.medium, .large])
    }
}
