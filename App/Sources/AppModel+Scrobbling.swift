import Foundation
import YTMCore

extension AppModel {
    func isConnecting(_ service: ScrobbleService) -> Bool { scrobbleWaits[ObjectIdentifier(service)] != nil }

    /// Waits, whatever Settings does, until `signIn` connects, is refused or is cancelled.
    func connect(_ service: ScrobbleService, signIn: @escaping @Sendable (ScrobbleService) async throws -> Void) {
        let id = ObjectIdentifier(service)
        scrobbleWaits[id]?.cancel()
        scrobbleWaits[id] = Task { [weak self] in
            let message: String?
            do {
                try await signIn(service)
                message = await service.username.map { String(localized: "Scrobbling to \(service.name) as \($0)") }
            } catch {
                // Cancelled, the user stopped waiting, which needs no word.
                message = Task.isCancelled ? nil : sentence(for: error)
            }
            guard let self, !Task.isCancelled else { return }
            scrobbleWaits[id] = nil
            if let message { showToast("\(message)") }
        }
    }

    func cancelConnect(_ service: ScrobbleService) {
        scrobbleWaits.removeValue(forKey: ObjectIdentifier(service))?.cancel()
    }
}
