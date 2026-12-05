import SwiftUI

/// A sheet's list of places to put something
struct PickerList<Rows: View>: View {
    @ViewBuilder let rows: Rows

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) { rows }
                .padding(.horizontal, 12)
        }
    }
}

struct PickerRow: View {
    let title: LocalizedStringResource
    var new = false
    /// The folder it is in, under the title
    var detail: String?
    /// Read for the tick, nil for none
    var tick: LocalizedStringResource?
    let action: () -> Void

    @Environment(\.theme) private var theme

    static let height: CGFloat = 48

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                if new {
                    IconView(icon: .add, size: 20, colour: theme.text)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(plain: title)
                        .scaledFont(14, weight: new ? .semibold : .regular)
                        .foregroundStyle(theme.text)
                    if let detail {
                        Label { Text(detail) } icon: { IconView(icon: .folder, size: 12, colour: theme.textSecondary) }
                            .scaledFont(12)
                            .foregroundStyle(theme.textSecondary)
                    }
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let tick {
                    IconView(icon: .check, size: 18, colour: theme.textSecondary)
                        .accessibilityLabel(Text(tick))
                }
            }
            .padding(.horizontal, 12)
            // Grows for a folder line at large text sizes
            .frame(minHeight: Self.height)
            .contentShape(Rectangle())
        }
        .buttonStyle(RowPress())
    }
}

/// A picker's rows while they load
struct PickerBones: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(0..<6, id: \.self) { index in
                Bone(width: Bone.length(index), height: 12)
                    .padding(.horizontal, 12)
                    .frame(height: PickerRow.height)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .skeleton()
    }
}
