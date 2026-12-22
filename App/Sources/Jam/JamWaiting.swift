import SwiftUI
import YTMPlayback

struct JamWaiting: View {
    let status: Jam.Status
    let name: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    var body: some View {
        GeometryReader { space in
            ScrollView {
                VStack(spacing: 0) {
                    Text("Jam").font(.headline).padding(.top, 27)
                    Spacer(minLength: 6)
                    JamMark()
                        .frame(height: min(221, space.size.height * 0.38))
                    Spacer(minLength: 6)
                    VStack(spacing: 12) {
                        Text(plain: status.label).font(.title.bold()).tracking(-0.55)
                            .accessibilityAddTraits(.isHeader)
                        Text("Your music won’t change until the host lets you in.")
                            .foregroundStyle(theme.textSecondary)
                            .frame(maxWidth: 270)
                        HStack(spacing: 9) {
                            JamAvatar(name: name, slot: 1, size: 30)
                            Text("Joining as").foregroundStyle(theme.textSecondary)
                            Text(verbatim: name).fontWeight(.semibold).lineLimit(2)
                        }
                        .font(.subheadline)
                        .padding(.top, 11)
                        .accessibilityElement(children: .combine)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    Spacer(minLength: 22)
                    Button {
                        app.player.leaveJam()
                        dismiss()
                    } label: {
                        Text("Cancel request").font(.headline).frame(maxWidth: .infinity, minHeight: 28)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .padding(.horizontal, 26)
                    .padding(.bottom, 14)
                }
                .foregroundStyle(theme.text)
                .frame(maxWidth: 480, minHeight: space.size.height)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }
}

/// Draw once at the sheet's size, with no animation clock while we wait
private struct JamMark: View {
    @Environment(\.theme) private var theme
    private static let heights: [CGFloat] = [5, 10, 6, 15, 12, 27, 41, 19, 9, 21, 34, 62, 46, 15, 25, 16, 33, 46, 29, 11, 15]
    private static let flower: Path = {
        var path = SVGPath.parse(
            "M 478 845 C 494 786 500 726 498 677 C 520 674 543 669 564 661 C 644 635 716 585 753 518 C 774 479 813 474 844 503 C 826 431 778 380 729 392 C 688 401 629 548 564 661"
            + " M 476 655 C 374 627 290 553 265 458 C 255 415 218 401 180 420 C 215 357 273 317 319 341 C 363 364 405 578 476 655"
            + " M 474 536 C 449 459 429 340 425 225 M 503 528 C 514 439 536 320 565 213 M 532 540 C 579 469 631 374 690 283"
        ).strokedPath(StrokeStyle(lineWidth: 38, lineCap: .round, lineJoin: .round))
        for point in [CGPoint(x: 425, y: 225), CGPoint(x: 565, y: 213), CGPoint(x: 690, y: 283)] {
            path.addEllipse(in: CGRect(x: point.x - 35, y: point.y - 35, width: 70, height: 70))
        }
        return path
    }()

    var body: some View {
        let pink = theme.jamColour(slot: 0)
        let violet = theme.jamColour(slot: 1)
        Canvas { context, size in
            context.translateBy(x: size.width / 2, y: size.height / 2)
            let scale = min(size.width / 390, size.height / 224)
            context.scaleBy(x: scale, y: scale)
            func ring(_ radius: CGFloat) -> Path {
                Path(ellipseIn: CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2))
            }
            context.fill(ring(92), with: .radialGradient(
                Gradient(colors: [pink.opacity(0.08), .clear]), center: .zero, startRadius: 0, endRadius: 92
            ))
            for (radius, alpha) in [(99.0, 0.08), (81, 0.13), (63, 0.22)] {
                context.stroke(ring(radius), with: .color(pink.opacity(alpha)), lineWidth: 0.85)
            }
            for side in [-1.0, 1.0] {
                let colour = side < 0 ? pink : violet
                for (index, height) in Self.heights.enumerated() {
                    let x = side * (193 - CGFloat(index) * 6.1)
                    let bar = CGRect(x: x - 1.65, y: -height / 2, width: 3.3, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: 1.65), with: .color(colour.opacity(0.12 + Double(index) * 0.029)))
                }
            }
            for (x, y, r) in [(-55.5, -59.0, 3.6), (53.0, 34.0, 2.9), (50.0, -85.5, 2.6), (-46.0, 88.0, 2.0)] {
                context.fill(ring(r).offsetBy(dx: x, dy: y), with: .color(y < 0 ? pink : violet))
            }
            for (x, y, width) in [(78.0, -47.0, 13.0), (-96.0, 39.0, 11.0)] {
                let box = CGRect(x: x - width / 2, y: y - width / 2, width: width, height: width)
                context.fill(IconShape(icon: .sparkle).path(in: box), with: .color(pink.opacity(0.78)))
            }
            context.fill(ring(50), with: .color(theme.panel.opacity(0.44)))
            context.stroke(ring(50), with: .color(pink.opacity(0.32)), lineWidth: 1)
            context.translateBy(x: -46, y: -46)
            context.scaleBy(x: 92.0 / 1024, y: 92.0 / 1024)
            context.fill(Self.flower, with: .style(Theme.lilyGradient))
        }
        .accessibilityHidden(true)
    }
}
