import Foundation
import Network
import Synchronization
import YTMAudio
import YTMCore

extension Downloads {
    nonisolated static func isNetwork(_ error: any Error) -> Bool {
        error is URLError || (error as? YTMError)?.kind == .network || error as? AudioFailure == .dropped
    }

    /// A few words for the Downloads page. Network and storage failures never land here, as they pause the whole queue.
    nonisolated static func shortReason(for error: any Error) -> String {
        switch (error as? AudioFailure, (error as? YTMError)?.kind) {
        case (.refused?, _), (_, .refused?): String(localized: "Refused by YouTube")
        case (.download?, _): String(localized: "YouTube sent no audio")
        case (.unsupported?, _): String(localized: "Format not supported")
        case (.damaged?, _), (.silent?, _): String(localized: "Damaged file")
        case (_, .unplayable?), (_, .unavailable?), (_, .notFound?): String(localized: "Not available")
        case (_, .notSignedIn?): String(localized: "Needs sign-in")
        default: String(localized: "Something went wrong")
        }
    }

    var canDownload: Bool {
        online == true && !(metered && settings.value.downloadOnWiFiOnly)
    }

    func rest() {
        guard resting == nil else { return }
        resting = Task { [weak self] in
            try? await Task.sleep(for: Self.retryAfter)
            guard let self, !Task.isCancelled else { return }
            resting = nil
            nextWantedIndex = 0
            reconcile()
        }
    }

    private struct NetworkPath: Equatable, Sendable {
        let online: Bool
        let metered: Bool
        let constrained: Bool
        let cellular: Bool
    }

    func watchNetwork() {
        guard watchesNetwork, monitor == nil else { return }
        let monitor = NWPathMonitor()
        self.monitor = monitor
        let (paths, sink) = AsyncStream.makeStream(of: NetworkPath.self, bufferingPolicy: .bufferingNewest(1))
        let last = Mutex<NetworkPath?>(nil)
        monitor.pathUpdateHandler = { path in
            let next = NetworkPath(
                online: path.status == .satisfied, metered: path.isExpensive, constrained: path.isConstrained,
                cellular: path.usesInterfaceType(.cellular)
            )
            let changed = last.withLock { previous in
                if previous == next { return false }
                previous = next
                return true
            }
            if changed { sink.yield(next) }
        }
        monitor.start(queue: DispatchQueue(label: "Lily.Downloads.network", qos: .utility))
        watching = Task { [weak self] in
            for await path in paths {
                self?.follow(online: path.online, metered: path.metered, constrained: path.constrained, cellular: path.cellular)
            }
        }
    }

    func follow(online: Bool, metered: Bool, constrained: Bool = false, cellular: Bool = false) {
        let could = canDownload
        let wasConstrained = self.constrained
        if self.online != online {
            self.online = online
            // Offline is when the list matters
            if !online { Task { await refreshSaved() } }
        }
        if online, self.metered != metered { self.metered = metered }
        if online, self.constrained != constrained { self.constrained = constrained }
        if online, self.cellular != cellular { self.cellular = cellular }
        if canDownload != could {
            networkChanged()
        } else if self.constrained != wasConstrained {
            if self.constrained {
                lyrics.loading?.cancel()
            } else {
                reconcile()
            }
        }
    }

    /// Stops downloads and the refresh on a network they may not use, on one they may, resumes and
    /// retries failed songs.
    func networkChanged() {
        guard canDownload else {
            for download in active.values { download.task.cancel() }
            active.removeAll()
            if !progressStorage.isEmpty { progress = [:] }
            nextWantedIndex = 0
            lyrics.loading?.cancel()
            cancelCollectionArtwork()
            refreshing?.cancel()
            refreshing = nil
            return
        }
        resume()
    }
}
