import Foundation
import os
import YTMAudio
import YTMCore

/// SponsorBlock's answers by video, kept a week, a download's for as long as it stays
struct SegmentMemory: Codable, Sendable {
    struct Entry: Codable, Sendable {
        let fetched: Date
        /// So turning on another kind asks again
        let asked: Set<SegmentCategory>
        let segments: [SkipSegment]
    }

    static let freshFor: TimeInterval = 7 * 24 * 60 * 60
    /// Videos kept besides downloads
    static let limit = 500

    var entries: [String: Entry] = [:]

    /// Categories still to ask for, empty when the kept answer is fresh and covers every one wanted
    func missing(for id: String, wanted: Set<SegmentCategory>, downloaded: Bool, now: Date = .now) -> Set<SegmentCategory> {
        guard let entry = entries[id] else { return wanted }
        let fresh = downloaded || (0..<Self.freshFor).contains(now.timeIntervalSince(entry.fetched))
        guard fresh else { return wanted }
        return wanted.subtracting(entry.asked)
    }

    /// Past the limit the oldest goes, never a download's
    mutating func keep(_ entry: Entry, for id: String, sparing kept: (String) -> Bool) {
        entries[id] = entry
        guard entries.count > Self.limit else { return }
        var spare = 0, oldest: (key: String, fetched: Date)?
        for (key, value) in entries where !kept(key) {
            spare += 1
            if oldest.map({ value.fetched < $0.fetched }) ?? true { oldest = (key, value.fetched) }
        }
        if spare > Self.limit, let oldest { entries[oldest.key] = nil }
    }
}

/// The player's SponsorBlock work, never observed
struct SegmentSkipping {
    var memory = SegmentMemory()
    /// Unset until start reads it, so nothing saves over the file before
    var loaded = false
    /// In-flight SponsorBlock fetches by video ID so rapid skips cancel stale lookups
    var asking: [String: Task<Void, Never>] = [:]
    /// Starts of parts skipped or undone this showing, so a clock still behind a skip or an Undo never skips again
    var passed: Set<Double> = []
    /// Wakes as the next part starts
    var timer: Task<Void, Never>?
}

/// A part just skipped, for the toast and its Undo
public struct SkippedSegment: Sendable {
    public let category: SegmentCategory
    /// Nil for one that ran to the song's end
    let undo: (start: Double, presentation: Int)?

    public var undoable: Bool { undo != nil }
}

extension PlayerController {
    /// Late by a tick at most, so a part is skipped only this soon after its start, never one sought into further on
    private static let segmentReach = 2.0
    /// A part's video may have been edited since it was marked
    private static let segmentLengthSlack = 2.0

    /// Music videos and episodes alone, as song versions and files have other timings
    func segmentCategories(for track: Track) -> Set<SegmentCategory> {
        guard jamGuest == nil, track.isVideo || track.isEpisode, !track.isUpload else { return [] }
        return settings.value.skipSegments.filter { $0.forEpisodes == track.isEpisode }
    }

    /// Ahead of play, so it never holds a start back, asks only for categories missing from a fresh cached answer
    func fetchSegments(for track: Track) {
        let id = track.id
        let wanted = segmentCategories(for: track)
        let downloaded = downloads.index.songs[id] != nil
        let toAsk = skipping.memory.missing(for: id, wanted: wanted, downloaded: downloaded)
        guard !toAsk.isEmpty, downloads.online != false, !downloads.constrained, !files.holds(id), skipping.asking[id] == nil else { return }
        let music = music
        let task = Task { [weak self] in
            let result = await Result { try await music.skipSegments(videoId: id, categories: toAsk) }
            // A cancelled lookup leaves the map alone, as one started since may be in it
            guard let self, !Task.isCancelled else { return }
            skipping.asking.removeValue(forKey: id)
            switch result {
            case .success(let found):
                let downloads = downloads
                let now = Date.now
                let existing = skipping.memory.entries[id].flatMap { entry in
                    let fresh = downloads.index.songs[id] != nil || (0..<SegmentMemory.freshFor).contains(now.timeIntervalSince(entry.fetched))
                    return fresh ? entry : nil
                }
                let asked = (existing?.asked ?? []).union(toAsk)
                let merged = ((existing?.segments ?? []).filter { !toAsk.contains($0.category) } + found)
                    .sorted { $0.start < $1.start }
                // Keep the older timestamp so previously fetched categories still age out on schedule
                let fetched = existing.map { min($0.fetched, now) } ?? now
                skipping.memory.keep(.init(fetched: fetched, asked: asked, segments: merged), for: id) { downloads.index.songs[$0] != nil }
                saveSegmentsSoon()
                // Asks again should a kind have been turned on while this was out
                if let current, current.id == id {
                    showSegments()
                    fetchSegments(for: current)
                }
            case .failure(let error):
                Logger.playback.debug("\(id, privacy: .private): could not ask SponsorBlock: \(sentence(for: error), privacy: .public)")
            }
        }
        skipping.asking[id] = task
    }

    func saveSegmentsSoon() {
        segmentSaving.schedule { [weak self] in self?.saveSegments() }
    }

    func saveSegments() {
        guard skipping.loaded else { return }
        segmentSaving.cancel()
        store.save(skipping.memory, to: .segments)
    }

    /// Read again on return should the file have been locked at launch
    public func loadSegments() async {
        guard !skipping.loaded, let read = await Self.readSegments(store), !skipping.loaded else { return }
        // Keeps what was fetched while locked, never yet written
        let fetched = skipping.memory.entries
        skipping.memory = read
        skipping.memory.entries.merge(fetched) { $1 }
        skipping.loaded = true
        if !fetched.isEmpty { saveSegmentsSoon() }
    }

    @concurrent
    private static func readSegments(_ store: FileStore) async -> SegmentMemory? {
        // Locked before first unlock it reads as none, and a save would lose it
        store.loadUnlessLocked(SegmentMemory.self, from: .segments, or: SegmentMemory())
    }

    /// The playing video's parts of the kinds on, none for the user's own file of it
    func showSegments() {
        var shown: [SkipSegment] = []
        if let current, let stream, !files.holds(stream.url), let entry = skipping.memory.entries[current.id] {
            let wanted = segmentCategories(for: current)
            let length = stream.duration ?? playback.duration
            shown = entry.segments.filter { segment in
                wanted.contains(segment.category) && (length <= 0 || segment.length.map { abs($0 - length) <= Self.segmentLengthSlack } ?? true)
            }
            if shown.count > 1 { shown = shown.sorted { $0.start < $1.start }.joined() }
        }
        if segments != shown { segments = shown }
        armSegmentSkip(at: currentTime)
    }

    /// A new showing plays every part again and drops stale in-flight SponsorBlock fetches
    func forgetSegments() {
        skipping.timer?.cancel()
        skipping.timer = nil
        skipping.passed = []
        cancelStaleSegmentFetches()
        if !segments.isEmpty { segments = [] }
    }

    /// Cancels in-flight SponsorBlock lookups that aren't for the current, next or downloaded tracks
    func cancelStaleSegmentFetches(keepPlayback: Bool = true) {
        guard !skipping.asking.isEmpty else { return }
        var keep = Set<String>()
        if keepPlayback {
            if let currentID = current?.id { keep.insert(currentID) }
            if let nextID = queue.peekNext(repeat: repeatMode).map(withPickedVersion)?.id { keep.insert(nextID) }
        }
        for (id, task) in skipping.asking where !keep.contains(id) && downloads.index.songs[id] == nil {
            task.cancel()
            skipping.asking.removeValue(forKey: id)
        }
    }

    /// Skips a part just begun, else wakes as the next one starts within a tick
    func armSegmentSkip(at position: Double) {
        skipping.timer?.cancel()
        skipping.timer = nil
        // A loop over a part would only jump out of it
        guard jamGuest == nil, isAdvancing, loop == nil, let segment = segments.first(where: { position < min($0.start + Self.segmentReach, $0.end) && !skipping.passed.contains($0.start) })
        else { return }
        let speed = max(audio.speed, 0.1)
        let wait = (segment.start - position) / speed
        guard wait > 0.02 else { return skipSegment(segment) }
        guard wait <= AudioPlayer.progressWindow(at: speed).seconds + 0.25 else { return }
        skipping.timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait), tolerance: .milliseconds(5))
            guard !Task.isCancelled, let self else { return }
            armSegmentSkip(at: currentTime)
        }
    }

    private func skipSegment(_ segment: SkipSegment) {
        let length = playback.duration
        // One running to the end lands just short of it as any seek does, so the song ends as usual with nothing to undo
        let ends = length > 0 && segment.end >= length - 1
        skipping.passed.insert(segment.start)
        segmentSkipSink.yield(SkippedSegment(category: segment.category, undo: ends ? nil : (segment.start, presentations)))
        move(to: segment.end, blending: true)
    }

    /// Back to the part's start, only while the same showing plays
    public func undoSkip(_ skipped: SkippedSegment) {
        guard jamGuest == nil, let undo = skipped.undo, undo.presentation == presentations else { return }
        move(to: undo.start)
    }
}
