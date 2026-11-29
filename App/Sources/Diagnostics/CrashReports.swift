import Foundation
import MetricKit

/// MetricKit's reports of Lily's crashes and freezes, kept to share by hand, as a sideloaded app has no crash service
nonisolated final class CrashReports: NSObject, MXMetricManagerSubscriber, Sendable {
    private static let shared = CrashReports()
    private static let folder = URL.cachesDirectory.appending(path: "Crash reports", directoryHint: .isDirectory)
    private static let kept = 20

    /// Given one that lives as long as the app, as MetricKit doesn't say it keeps its subscribers
    static func start() {
        MXMetricManager.shared.add(shared)
    }

    /// Newest first
    @concurrent
    static func files() async -> [URL] {
        stored()
    }

    @concurrent
    static func clear() async {
        try? FileManager.default.removeItem(at: folder)
    }

    /// MetricKit names no queue for this, so the writing is sent off it
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        let reports = payloads
            .filter { !($0.crashDiagnostics ?? []).isEmpty || !($0.hangDiagnostics ?? []).isEmpty }
            .enumerated()
            .map { (name: Self.name($1.timeStampEnd, $0), json: $1.jsonRepresentation()) }
        guard !reports.isEmpty else { return }
        Task.detached(priority: .utility) { Self.keep(reports) }
    }

    private static func keep(_ reports: [(name: String, json: Data)]) {
        let files = FileManager.default
        try? files.createDirectory(at: folder, withIntermediateDirectories: true)
        for report in reports {
            try? report.json.write(to: folder.appending(path: report.name), options: .atomic)
        }
        for old in stored().dropFirst(kept) {
            try? files.removeItem(at: old)
        }
    }

    /// The names hold an ISO 8601 time, so they sort by when each report was made
    private static func stored() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// The index keeps apart reports of one delivery that end in the same second
    private static func name(_ end: Date, _ index: Int) -> String {
        "Lily report \(end.formatted(Date.ISO8601FormatStyle(timeSeparator: .omitted))) \(index).json"
    }
}
