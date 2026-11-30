import Foundation
import MetricKit

/// Kept to share by hand, as a sideloaded app has no crash service
nonisolated final class CrashReports: NSObject, MXMetricManagerSubscriber, Sendable {
    private static let shared = CrashReports()
    private static let folder = URL.cachesDirectory.appending(path: "Crash reports", directoryHint: .isDirectory)
    private static let kept = 20

    /// Shared, as MetricKit may not retain its subscribers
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

    /// MetricKit names no queue, so writing is sent off it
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

    /// Names hold an ISO 8601 time, so they sort by date
    private static func stored() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    /// The index separates reports of one delivery ending in the same second
    private static func name(_ end: Date, _ index: Int) -> String {
        "Lily report \(end.formatted(Date.ISO8601FormatStyle(timeSeparator: .omitted))) \(index).json"
    }
}
