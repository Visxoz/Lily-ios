import Foundation
import Synchronization
import Testing
@testable import YTMCore

@Suite(.timeLimit(.minutes(1))) struct ScrobbleDeliveryTests {
    private typealias Pending = ScrobbleService.Pending
    private let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let track = Track(id: "v", title: "Song", artists: [ArtistRef(id: nil, name: "Artist")])

    private func service(_ store: FileStore, submit: @escaping ScrobbleService.Submit) throws -> ScrobbleService {
        let data = try JSONEncoder().encode(ScrobbleService.Session(name: "Listener", key: "test"))
        return ScrobbleService(
            name: "Test", client: .listenBrainz, item: UUID().uuidString, file: .listens, store: store,
            readSession: { _ in .data(data) }, submit: submit
        )
    }

    private func waitFor(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(2)) }
        try #require(await condition())
    }

    @Test func aRelaunchFindsTheSessionButWaitsForTheRouteBeforeSending() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        var saved = Pending()
        saved.hold(for: "Listener")
        saved.push(.init(artist: "Artist", track: "First", timestamp: 1))
        store.save(saved, to: .listens)
        let requests = Mutex<[[Int64]]>([])
        let service = try service(store) { _, batch, _ in
            requests.withLock { $0.append(batch.map(\.timestamp)) }
            return []
        }
        #expect(await service.username == "Listener")
        await service.setOnline(false)
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 2))
        let offlineRequests = requests.withLock(\.self)
        #expect(offlineRequests.isEmpty)
        #expect(await service.retryAt == nil)
        #expect(store.load(Pending.self, from: .listens)?.plays.map(\.timestamp) == [1, 2])
        await service.setOnline(true)
        try await waitFor { store.load(Pending.self, from: .listens)?.isEmpty == true }
        let sentBatches = requests.withLock(\.self)
        #expect(sentBatches == [[1, 2]])
    }

    @Test func offlinePlaysSurviveOnDiskThenGoOldestFirstInBatches() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let requests = Mutex<[[Int64]]>([])
        let service = try service(store) { _, batch, _ in
            requests.withLock { $0.append(batch.map(\.timestamp)) }
            return []
        }
        await service.setOnline(false)
        let timestamps = Array(Int64(1)...52)
        for time in timestamps { await service.scrobble(track, startedAt: Date(timeIntervalSince1970: Double(time))) }
        let pending = try #require(store.load(Pending.self, from: .listens))
        #expect(pending.account == "Listener")
        #expect(pending.plays.map(\.timestamp) == timestamps)
        let offlineRequests = requests.withLock(\.self)
        #expect(offlineRequests.isEmpty)
        #expect(await service.retry == nil)

        await service.setOnline(true)
        try await waitFor { store.load(Pending.self, from: .listens)?.isEmpty == true }
        let sentBatches = requests.withLock(\.self)
        #expect(sentBatches == [Array(timestamps.prefix(50)), Array(timestamps.suffix(2))])
    }

    @Test func goingOfflineStopsTheRetryTimerButKeepsTheProvidersDeadline() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let requests = Mutex<[[Int64]]>([])
        let service = try service(store) { _, batch, _ in
            let count = requests.withLock {
                $0.append(batch.map(\.timestamp))
                return $0.count
            }
            if count == 1 { throw ScrobbleService.Failure.failed("Busy") }
            return []
        }
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 1))
        try await waitFor { await service.retry != nil }
        let first = try #require(await service.retry)
        let deadline = try #require(await service.retryAt)
        await service.setOnline(false)
        #expect(first.isCancelled)
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 2))
        #expect(await service.retry == nil)
        #expect(await service.retryAt == deadline)
        await service.setOnline(true)
        let resumed = try #require(await service.retry)
        #expect(await service.retryAt == deadline)
        let beforeThird = requests.withLock(\.self)
        #expect(beforeThird == [[1]])

        // Another counted play while online has always brought the next attempt forward
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 3))
        try await waitFor { store.load(Pending.self, from: .listens)?.isEmpty == true }
        #expect(resumed.isCancelled)
        #expect(await service.retryAt == nil)
        let afterThird = requests.withLock(\.self)
        #expect(afterThird == [[1], [1, 2, 3]])
    }

    @Test func aReplyWhileOfflineAcknowledgesOnlyThatBatch() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let requests = Mutex<[[Int64]]>([])
        let (blocked, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let service = try service(store) { _, batch, _ in
            requests.withLock { $0.append(batch.map(\.timestamp)) }
            for await _ in blocked {}
            return []
        }
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 1))
        try await waitFor { requests.withLock { $0.count == 1 } }
        await service.setOnline(false)
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 2))
        release.finish()
        try await waitFor { store.load(Pending.self, from: .listens)?.plays.map(\.timestamp) == [2] }
        let whileOffline = requests.withLock(\.self)
        #expect(whileOffline == [[1]])
        await service.setOnline(true)
        try await waitFor { store.load(Pending.self, from: .listens)?.isEmpty == true }
        let afterOnline = requests.withLock(\.self)
        #expect(afterOnline == [[1], [2]])
    }

    @Test func refusingTheLastPlayLeavesNoTimer() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let service = try service(store) { _, _, _ in throw ScrobbleService.Failure.rejected("Invalid") }
        await service.scrobble(track, startedAt: .now)
        try await waitFor { store.load(Pending.self, from: .listens)?.isEmpty == true }
        #expect(await service.retry == nil)
        #expect(await service.retryAt == nil)
    }

    @Test func rapidNowPlayingCancelsPreviousInFlightRequest() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let data = try JSONEncoder().encode(ScrobbleService.Session(name: "Listener", key: "test"))
        let started = Mutex<[String]>([])
        let cancelled = Mutex<[String]>([])
        let service = ScrobbleService(
            name: "Test", client: .listenBrainz, item: UUID().uuidString, file: .listens, store: store,
            readSession: { _ in .data(data) },
            sendNowPlaying: { _, play, _ in
                started.withLock { $0.append(play.track) }
                if play.track == "First" {
                    do {
                        try await Task.sleep(for: .seconds(30))
                    } catch {
                        cancelled.withLock { $0.append(play.track) }
                        throw error
                    }
                }
            }
        )
        let firstTrack = Track(id: "a", title: "First", artists: [ArtistRef(id: nil, name: "Artist")])
        let secondTrack = Track(id: "b", title: "Second", artists: [ArtistRef(id: nil, name: "Artist")])
        let firstTask = Task { await service.nowPlaying(firstTrack) }
        try await waitFor { started.withLock { $0.contains("First") } }
        await service.nowPlaying(secondTrack)
        await firstTask.value
        let cancelledTracks = cancelled.withLock { $0 }
        let startedTracks = started.withLock { $0 }
        #expect(cancelledTracks == ["First"])
        #expect(startedTracks == ["First", "Second"])
    }

    @Test func loveSkipsRequestsWhileOffline() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let data = try JSONEncoder().encode(ScrobbleService.Session(name: "Listener", key: "test"))
        let sent = Mutex<[String]>([])
        let service = ScrobbleService(
            name: "Last.fm", client: .lastFM(.init(apiKey: "k", apiSecret: "s")), item: UUID().uuidString,
            file: .scrobbles, store: store,
            readSession: { _ in .data(data) },
            sendLove: { play, loved, _, _ in
                sent.withLock { $0.append("\(play.track):\(loved)") }
            }
        )
        await service.setOnline(false)
        await service.love(track, true)
        let sentOffline = sent.withLock { $0 }
        #expect(sentOffline.isEmpty)
        await service.setOnline(true)
        await service.love(track, true)
        let sentOnline = sent.withLock { $0 }
        #expect(sentOnline == ["Song:true"])
    }

    @Test func rateLimitedBatchHonoursServerBackoffDelay() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let before = ContinuousClock.now
        let service = try service(store) { _, _, _ in
            throw ScrobbleService.Failure.rateLimited(.seconds(120))
        }
        await service.scrobble(track, startedAt: .now)
        try await waitFor { await service.retryAt != nil }
        let deadline = try #require(await service.retryAt)
        #expect(deadline - before >= .seconds(110), "must honour the 120 s Retry-After instead of 60 s default")
    }

    @Test func newScrobbleDoesNotBypassActiveRateLimitCooldown() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let requests = Mutex<[[Int64]]>([])
        let service = try service(store) { _, batch, _ in
            requests.withLock { $0.append(batch.map(\.timestamp)) }
            throw ScrobbleService.Failure.rateLimited(.seconds(120))
        }
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 1))
        try await waitFor { await service.rateLimitedUntil != nil }
        let timer = try #require(await service.retry)
        let deadline = try #require(await service.rateLimitedUntil)

        // A new scrobble queues on disk without cancelling or bypassing the server's rate-limit cooldown
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 2))
        try await Task.sleep(for: .milliseconds(25))
        #expect(!timer.isCancelled)
        #expect(await service.rateLimitedUntil == deadline)
        let sentBatches = requests.withLock(\.self)
        #expect(sentBatches == [[1]])
        #expect(store.load(Pending.self, from: .listens)?.plays.map(\.timestamp) == [1, 2])
    }

    @Test func repeatedZeroRateLimitBacksOffExponentially() async throws {
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileStore(directory: directory)
        let data = try JSONEncoder().encode(ScrobbleService.Session(name: "Listener", key: "test"))
        let attempts = Mutex<[ContinuousClock.Instant]>([])
        let service = ScrobbleService(
            name: "Test", client: .listenBrainz, item: UUID().uuidString, file: .listens, store: store,
            baseRateLimitBackoff: .milliseconds(25),
            readSession: { _ in .data(data) },
            submit: { _, _, _ in
                let count = attempts.withLock { list -> Int in
                    list.append(.now)
                    return list.count
                }
                if count <= 3 { throw ScrobbleService.Failure.rateLimited(.zero) }
                return []
            }
        )
        await service.scrobble(track, startedAt: Date(timeIntervalSince1970: 1))
        try await waitFor { store.load(Pending.self, from: .listens)?.isEmpty == true }
        let times = attempts.withLock { $0 }
        #expect(times.count == 4)
        // Doubling from 25 ms to 50 ms then 100 ms stops spinning when Retry-After is zero
        #expect(times[1] - times[0] >= .milliseconds(20))
        #expect(times[2] - times[1] >= .milliseconds(40))
        #expect(times[3] - times[2] >= .milliseconds(80))
        #expect(await service.rateLimitedUntil == nil)
    }
}
