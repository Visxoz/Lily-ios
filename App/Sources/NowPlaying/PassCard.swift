import SwiftUI
import WebKit

/// Cloudflare's widget on a small card, in a window of its own so it sits over any sheet or Now Playing without
/// touching their presentation. It takes the check's own web view, so the challenge carries on rather than reloading.
@MainActor
final class PassCard {
    private let window: UIWindow
    private let host: CardHost
    private let web: WKWebView

    init(scene: UIWindowScene, web: WKWebView, theme: Theme, notNow: @escaping () -> Void) {
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.scrollView.bounces = false
        web.scrollView.pinchGestureRecognizer?.isEnabled = false
        web.allowsLinkPreview = false
        web.alpha = 1
        web.isUserInteractionEnabled = true
        web.accessibilityElementsHidden = false
        // Clips the page down to the widget
        let clip = UIView()
        clip.clipsToBounds = true
        clip.addSubview(web)
        let host = CardHost(rootView: PassCardView(clip: clip, widget: .zero, theme: theme, notNow: notNow))
        host.view.backgroundColor = .clear
        // VoiceOver keeps to the card while it's up
        host.view.accessibilityViewIsModal = true
        let window = CardWindow(windowScene: scene)
        window.windowLevel = .alert
        // The widget follows the page's scheme, so it matches the card where Cloudflare allows
        window.overrideUserInterfaceStyle = theme.isLight ? .light : .dark
        window.rootViewController = host
        window.alpha = 0
        window.isHidden = false
        UIView.animate(withDuration: 0.22) { window.alpha = 1 }
        UIAccessibility.post(notification: .screenChanged, argument: host.view)
        self.web = web
        self.host = host
        self.window = window
    }

    /// `box` is where the widget sits in the web view; one wider than the card is cut evenly from both sides
    func place(_ box: CGRect) {
        // The card's inner width: at most 360 within 16 pt margins, less its 20 pt padding and the well's 8
        let width = min(box.width, min(window.bounds.width - 32, 360) - 56)
        let size = CGSize(width: width, height: box.height)
        web.frame.origin = CGPoint(x: -box.minX - (box.width - width) / 2, y: -box.minY)
        if host.rootView.widget != size { host.rootView.widget = size }
    }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
    }
}

/// Never key, so nothing on the card can bring up the keyboard and the app's own window keeps its focus
private final class CardWindow: UIWindow {
    override var canBecomeKey: Bool { false }
}

/// The card presents nothing of its own, so a share or link sheet the page raises after a tap goes nowhere
private final class CardHost: UIHostingController<PassCardView> {
    override func present(_ controller: UIViewController, animated: Bool, completion: (() -> Void)? = nil) {}
}

private struct PassCardView: View {
    let clip: UIView
    var widget: CGSize
    let theme: Theme
    let notNow: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            VStack(spacing: 6) {
                Text("One quick check")
                    .scaledFont(18, weight: .bold)
                    .foregroundStyle(theme.text)
                    .accessibilityAddTraits(.isHeader)
                Text("Cloudflare wants to confirm you're human before Monochrome sends lossless audio.")
                    .scaledFont(14)
                    .foregroundStyle(theme.textSecondary)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            WidgetFrame(clip: clip)
                .frame(width: widget.width, height: widget.height)
                .padding(8)
                // A soft well, so a light widget on a dark card still looks set in place
                .background(theme.hover, in: .rect(cornerRadius: 12))
            PillButton(title: "Not now", action: notNow)
        }
        .padding(20)
        .frame(maxWidth: 360)
        .background {
            RoundedRectangle(cornerRadius: 16)
                .fill(theme.menu)
                .strokeBorder(theme.divider)
                .shadow(color: theme.shadow, radius: 24, y: 12)
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { theme.shadowSoft.ignoresSafeArea() }
        .environment(\.theme, theme)
        .cappedTypeSize()
    }
}

private struct WidgetFrame: UIViewRepresentable {
    let clip: UIView

    func makeUIView(context: Context) -> UIView { clip }

    func updateUIView(_ view: UIView, context: Context) {}
}
