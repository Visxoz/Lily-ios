import AuthenticationServices
import UIKit
import YTMCore

/// Native OAuth2 sheet for Discord sign-in, returning the callback URL without logging it
enum DiscordOAuthSession {
    static func authenticate(request: DiscordOAuthRequest) async throws -> URL {
        try Task.checkCancellation()
        let holder = SessionHolder()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                holder.start(request: request, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in holder.cancel() }
        }
    }
}

private final class SessionHolder {
    private var session: ASWebAuthenticationSession?
    private var provider: PresentationContextProvider?
    private var continuation: CheckedContinuation<URL, any Error>?
    private var cancelled = false

    private static var unavailableError: YTMError {
        YTMError(.unavailable, String(localized: "Couldn't open Discord sign-in."))
    }

    func start(request: DiscordOAuthRequest, continuation: CheckedContinuation<URL, any Error>) {
        guard !cancelled else {
            continuation.resume(throwing: CancellationError())
            return
        }
        guard let anchor = PresentationContextProvider.resolveAnchor() else {
            continuation.resume(throwing: Self.unavailableError)
            return
        }
        let provider = PresentationContextProvider(anchor: anchor)
        let session = ASWebAuthenticationSession(
            url: request.authorizeURL,
            callback: .customScheme(request.callbackScheme)
        ) { @Sendable [weak self] callbackURL, error in
            Task { @MainActor in
                self?.finish(callbackURL: callbackURL, error: error)
            }
        }
        session.presentationContextProvider = provider
        // Shared browser cookies let Safari passkeys and existing Discord sessions finish in one tap
        session.prefersEphemeralWebBrowserSession = false
        self.continuation = continuation
        self.provider = provider
        self.session = session
        guard session.start() else {
            let pending = self.continuation
            clear()
            pending?.resume(throwing: Self.unavailableError)
            return
        }
    }

    func cancel() {
        cancelled = true
        let activeSession = session
        let pending = continuation
        clear()
        activeSession?.cancel()
        pending?.resume(throwing: CancellationError())
    }

    private func finish(callbackURL: URL?, error: (any Error)?) {
        guard let pending = continuation else { return }
        clear()
        if let callbackURL {
            pending.resume(returning: callbackURL)
        } else if let authError = error as? ASWebAuthenticationSessionError, authError.code == .canceledLogin {
            pending.resume(throwing: CancellationError())
        } else {
            pending.resume(throwing: Self.unavailableError)
        }
    }

    private func clear() {
        session?.presentationContextProvider = nil
        session = nil
        provider = nil
        continuation = nil
    }
}

private final class PresentationContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    private let anchor: ASPresentationAnchor

    init(anchor: ASPresentationAnchor) {
        self.anchor = anchor
        super.init()
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        if !anchor.isHidden, anchor.windowScene != nil {
            return anchor
        }
        return Self.resolveAnchor() ?? anchor
    }

    /// Picks a visible hosted window across all connected scenes for iPhone Duo and multi-window support
    static func resolveAnchor() -> ASPresentationAnchor? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScenes = scenes.filter { $0.activationState == .foregroundActive }
        return activeScenes.compactMap(\.keyWindow).first { !$0.isHidden }
            ?? scenes.compactMap(\.keyWindow).first { !$0.isHidden }
            ?? activeScenes.flatMap(\.windows).first { !$0.isHidden && $0.windowLevel == .normal }
            ?? scenes.flatMap(\.windows).first { !$0.isHidden && $0.windowLevel == .normal }
    }
}
