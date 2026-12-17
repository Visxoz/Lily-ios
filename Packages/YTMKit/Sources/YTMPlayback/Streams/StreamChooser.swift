import Foundation
import os
import Synchronization
import YTMAudio
import YTMCore

public enum PremiumStatus: Sendable {
    case unknown, premium, notPremium

    public var summary: String {
        switch self {
        case .premium: String(localized: "Active: playing 256 kbps Premium streams.")
        case .notPremium: String(localized: "This account has no Premium; playing standard streams.")
        case .unknown: String(localized: "When signed in with YouTube Premium, plays 256 kbps Opus.")
        }
    }
}

struct PremiumCounters {
    /// Songs in a row without Premium formats before an unknown account counts as without it, as some songs simply
    /// have no Premium version.
    static let notPremiumAfter = 3
    /// For a known Premium account, reached by a lapsed subscription or many music videos
    static let lapsedAfter = 20
    /// Cool-off after Premium keeps failing
    static let backoff = Duration.seconds(10 * 60)
    /// Time between background checks of an account taken as without Premium
    static let recheckEvery: TimeInterval = 24 * 60 * 60
    static let maxErrors = 3

    private(set) var status: PremiumStatus
    /// Songs in a row that offered no Premium formats.
    private var misses = 0
    /// Premium requests in a row that failed outright.
    private var errors = 0
    private var pausedUntil: ContinuousClock.Instant?
    /// Wall time for the next background recheck, persisted so launches don't spam checks
    var recheckAt: Date?

    /// `known`: the account has been served Premium formats before; `none`: it was last taken as without Premium.
    init(known: Bool, none: Bool, recheckAt: Date? = nil) {
        status = known ? .premium : none ? .notPremium : .unknown
        self.recheckAt = status == .notPremium ? recheckAt : nil
    }

    /// Whether to go straight to the free stream.
    func skipped(at now: ContinuousClock.Instant) -> Bool {
        status == .notPremium || pausedUntil.map { now < $0 } == true
    }

    /// Claims the background check when due, so only one runs.
    mutating func takeRecheck(at now: Date = .now) -> Bool {
        guard status == .notPremium else { return false }
        if let recheckAt, recheckAt > now, recheckAt.timeIntervalSince(now) <= Self.recheckEvery { return false }
        recheckAt = now.addingTimeInterval(Self.recheckEvery)
        return true
    }

    mutating func resetRecheck() {
        recheckAt = nil
    }

    mutating func recordPremium() {
        status = .premium
        misses = 0
        errors = 0
        recheckAt = nil
    }

    mutating func recordMiss(at now: Date = .now) {
        misses += 1
        if misses >= (status == .premium ? Self.lapsedAfter : Self.notPremiumAfter) {
            status = .notPremium
            recheckAt = now.addingTimeInterval(Self.recheckEvery)
        }
    }

    /// Returns whether this error started a cool-off.
    mutating func recordError(at now: ContinuousClock.Instant) -> Bool {
        errors += 1
        guard errors >= Self.maxErrors else { return false }
        errors = 0
        pausedUntil = now + Self.backoff
        return true
    }
}

/// Chooses between the Premium and the free stream for a song. Safe to call from anywhere: the counters' lock is
/// never held across an await.
final class StreamChooser: Sendable {
    private static let recheckQueue = DispatchQueue(label: "Lily.StreamChooser.recheck", qos: .utility)

    private struct TransferScope: Hashable {
        let signedIn: Bool
        let quality: AudioQuality
    }

    private struct CounterState: Sendable {
        var counters: PremiumCounters
        var epoch: UInt64 = 0
        var transfers: [TransferScope: AudioTransfers] = [:]
        /// Download batches can stop trying both paths without moving the account's status
        var softMisses = 0
    }

    struct PlainRequest: Hashable, Sendable {
        let account: Int
        let videoId: String
        let quality: AudioQuality
        let signedIn: Bool
    }

    struct PremiumRequest: Hashable, Sendable {
        let account: UInt64
        let videoId: String
        let anyFormat: Bool
        var maxKbps: Int? = nil
        var wantTracking: Bool = true
    }

    private enum WebAttempt {
        case notTried
        case refused
        case failed
    }

    // Playback, Cast and Downloads can want the same answer, each still makes its own fallback and counting decisions
    let plainRequests = Joined<PlainRequest, ResolvedStream>()
    let premiumRequests = Joined<PremiumRequest, PremiumOutcome>()
    private let music: any MusicService
    let recheckFile: URL?
    private let counterState = Mutex(CounterState(counters: PremiumCounters(known: false, none: false)))
    private let refused = Mutex(RefusedSongs())

    init(music: any MusicService, recheckFile: URL? = nil) {
        self.music = music
        self.recheckFile = recheckFile
    }

    var status: PremiumStatus { counterState.withLock(\.counters.status) }

    func transfers(signedIn: Bool, quality: AudioQuality) -> AudioTransfers {
        let scope = TransferScope(signedIn: signedIn, quality: quality)
        return counterState.withLock { state in
            if let active = state.transfers[scope] { return active }
            let active = AudioTransfers()
            state.transfers[scope] = active
            return active
        }
    }

    func sabrFetch(for stream: ResolvedStream) -> AudioItem.Fetch? {
        music.sabrFetch(for: stream)
    }

    func seed(known: Bool, none: Bool, recheckAt: Date? = nil) {
        counterState.withLock {
            $0.epoch += 1
            $0.transfers.removeAll()
            $0.counters = PremiumCounters(known: known, none: none, recheckAt: recheckAt)
            $0.softMisses = 0
        }
    }

    /// Lets a quality change re-probe Premium sooner
    func resetRecheck() {
        counterState.withLock {
            $0.counters.resetRecheck()
            $0.softMisses = 0
        }
        persistRecheck(nil)
    }

    /// For another account, which YouTube may refuse less
    func reset() {
        seed(known: false, none: false, recheckAt: nil)
        refused.withLock { $0.clear() }
        persistRecheck(nil)
    }

    /// Reads the persisted next-recheck wall time off the main actor
    @concurrent
    static func readRecheck(from file: URL?) async -> Date? {
        guard let file else { return nil }
        return recheckQueue.sync {
            guard let data = try? Data(contentsOf: file) else { return nil }
            return try? JSONDecoder().decode(Date.self, from: data)
        }
    }

    private func persistRecheck(_ date: Date?) {
        guard let file = recheckFile else { return }
        Self.recheckQueue.async {
            if let date, let data = try? JSONEncoder().encode(date) {
                file.save(data, log: .playback)
            } else {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// So a chosen song gets a real try despite a refusal within the hour
    func forgetRefusal(of videoId: String) {
        refused.withLock { $0.remove(videoId) }
    }

    /// `wantPremium` means signed in at High, downloads pass no `counting` as music videos lack Premium formats
    /// A `reopening` song's failures say nothing of the account, a recent refusal fails at once
    @concurrent
    func resolve(
        videoId: String, wantPremium: Bool, signedIn: Bool, quality: AudioQuality, upload: Bool = false, counting: Bool = true,
        reopening: Bool = false, video: Bool = false, softSkip: Bool = false, wantTracking: Bool = true
    ) async throws -> ResolvedStream {
        if upload {
            return try await uploaded(
                videoId, signedIn: signedIn, quality: quality, wantTracking: wantTracking, reopening: reopening
            )
        }
        let (refusal, epoch) = refused.withLock { ($0.refusal(of: videoId), $0.epoch) }
        if let refusal { throw refusal }
        var webAttempt = WebAttempt.notTried
        // Whether the Premium path answered, so a copy kept of this has nothing better to wait for
        var premiumPath = false
        if wantPremium {
            let skipped = counterState.withLock {
                $0.counters.skipped(at: .now)
                    || (!counting && softSkip && $0.counters.status == .unknown && $0.softMisses >= PremiumCounters.notPremiumAfter)
            }
            if !skipped {
                switch try await premium(
                    videoId, counting: counting, reopening: reopening, video: video, softSkip: softSkip,
                    wantTracking: wantTracking, webAttempt: &webAttempt
                ) {
                case .stream(var stream):
                    stream.asked = StreamAsk(quality: quality, premiumPath: true)
                    return stream
                case .noPremiumFormats: premiumPath = true
                case nil: break
                }
            } else if counting, !video, let taken = counterState.withLock({ state -> (next: Date?, epoch: UInt64)? in
                guard state.counters.takeRecheck(at: .now) else { return nil }
                return (state.counters.recheckAt, state.epoch)
            }) {
                persistRecheck(taken.next)
                // Checked off the playback path: this song plays the free stream at once, and the next one gets
                // Premium if it is back.
                Task { [self] in await recheck(videoId, epoch: taken.epoch) }
            }
        }
        var stream = try await free(
            videoId, signedIn: signedIn, quality: quality, keepingRefusalFrom: epoch, webAttempt: webAttempt,
            reopening: reopening, wantTracking: wantTracking
        )
        // A lesser client's copy plays only offline, so the better stream is asked for again
        stream.asked = stream.isLesser ? nil : StreamAsk(quality: quality, premiumPath: premiumPath)
        return stream
    }

    /// Asks the path that gave the stream, so it comes back as the same file: a free stream, web-client ones too, is
    /// asked of the plain-URL clients in format `itag`, so one googlevideo refuses still plays. `cutOff` names the
    /// client whose fresh URL was refused too, asked last from now on. Counts nothing towards the Premium counters,
    /// as the song already counted when first resolved, but has the player checked sooner.
    @concurrent
    func refresh(
        videoId: String, wasPremium: Bool, itag: Int, cutOff: String?, signedIn: Bool, quality: AudioQuality, upload: Bool
    ) async throws -> ResolvedStream {
        Logger.playback.info("\(videoId, privacy: .private): stream refused partway; asking for a fresh URL")
        if upload {
            // Same player script as Premium URLs
            await music.suspectPremiumPlayer()
            return try await uploaded(
                videoId, signedIn: signedIn, quality: quality, wantTracking: false, awaitFresh: true, reopening: true
            )
        }
        if let cutOff { await music.cutOffStreams(of: cutOff) }
        guard wasPremium else {
            return try await free(videoId, signedIn: signedIn, quality: quality, itag: itag, wantTracking: false)
        }
        await music.suspectPremiumPlayer()
        guard signedIn, case .stream(let stream) = try await music.premiumStream(
            videoId: videoId, anyFormat: false, maxKbps: nil, wantTracking: false, awaitFresh: true
        ) else {
            throw YTMError(.unplayable, String(localized: "The Premium stream couldn't be had again."))
        }
        return stream
    }

    /// Nil when the path failed. A known Premium account takes any format from the same answer, which saves asking
    /// the free clients.
    private func premium(
        _ videoId: String, counting: Bool, reopening: Bool, video: Bool, softSkip: Bool, wantTracking: Bool,
        webAttempt: inout WebAttempt
    ) async throws -> PremiumOutcome? {
        let (known, epoch) = counterState.withLock { ($0.counters.status == .premium, $0.epoch) }
        do {
            let outcome = try await fetchPremium(
                videoId, epoch: epoch, anyFormat: known, wantTracking: wantTracking, reopening: reopening
            )
            let offered = if case .stream(let stream) = outcome { stream.isPremium } else { false }
            let changed = counterState.withLock { state -> (Bool, Date?) in
                guard state.epoch == epoch else { return (false, nil) }
                if offered {
                    state.softMisses = 0
                } else if !counting, softSkip, !video {
                    state.softMisses += 1
                }
                guard counting else { return (false, nil) }
                let before = state.counters.recheckAt
                if offered { state.counters.recordPremium() } else if !video { state.counters.recordMiss() }
                return (state.counters.recheckAt != before, state.counters.recheckAt)
            }
            if changed.0 { persistRecheck(changed.1) }
            return outcome
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as YTMError where error == .playerUnprepared {
            // Not the account's fault, so not counted.
            Logger.playback.info("\(videoId, privacy: .private): could not prepare the player; using the free stream")
            webAttempt = .failed
        } catch let error as YTMError where error.kind == .unavailable {
            // The song's fault, not the account's or the player script's
            Logger.playback.info("\(videoId, privacy: .private): Premium path refused it: \(error.message, privacy: .public)")
            webAttempt = .refused
        } catch let error as YTMError where counting && error.kind == .network {
            // No answer says nothing of Premium and the free clients would get none either, so a cached copy plays,
            // a download still asks them as the web client alone may be slow
            throw error
        } catch {
            Logger.playback.info("\(videoId, privacy: .private): Premium path failed, using the free stream: \(sentence(for: error), privacy: .public)")
            webAttempt = .failed
            if counting, !reopening {
                await music.suspectPremiumPlayer()
                if counterState.withLock({ $0.epoch == epoch && $0.counters.recordError(at: .now) }) {
                    Logger.playback.info("Premium requests keep failing; using free streams for 10 minutes")
                }
            }
        }
        return nil
    }

    /// Private, so signed-in client only, and never Premium so none retries free
    private func uploaded(
        _ videoId: String, signedIn: Bool, quality: AudioQuality, wantTracking: Bool = true,
        awaitFresh: Bool = false, reopening: Bool = false
    ) async throws -> ResolvedStream {
        guard signedIn else { throw YTMError(.notSignedIn, String(localized: "Sign in to play your uploads.")) }
        let epoch = counterState.withLock(\.epoch)
        guard case .stream(var stream) = try await fetchPremium(
            videoId, epoch: epoch, anyFormat: true, maxKbps: quality.maxKbps,
            wantTracking: wantTracking, awaitFresh: awaitFresh, reopening: reopening
        ) else {
            throw YTMError(.unplayable, String(localized: "YouTube offered no audio the app can play."))
        }
        stream.isPremium = false
        stream.asked = StreamAsk(quality: quality, premiumPath: true)
        return stream
    }

    private func fetchPremium(
        _ videoId: String, epoch: UInt64, anyFormat: Bool, maxKbps: Int? = nil,
        wantTracking: Bool, awaitFresh: Bool = false, reopening: Bool = false
    ) async throws -> PremiumOutcome {
        let ask = { @Sendable [music] in
            try await music.premiumStream(
                videoId: videoId, anyFormat: anyFormat, maxKbps: maxKbps, wantTracking: wantTracking, awaitFresh: awaitFresh
            )
        }
        guard !reopening else { return try await ask() }
        let key = PremiumRequest(account: epoch, videoId: videoId, anyFormat: anyFormat, maxKbps: maxKbps, wantTracking: wantTracking)
        // Untracked downloads can share a tracked resolve, never the reverse
        var tracked = key
        tracked.wantTracking = true
        return try await premiumRequests.value(for: key, joining: wantTracking ? nil : tracked, ask)
    }

    private func recheck(_ videoId: String, epoch: UInt64) async {
        do {
            switch try await music.premiumStream(videoId: videoId, anyFormat: false, maxKbps: nil, wantTracking: false) {
            case .stream:
                let update = counterState.withLock { state -> (accepted: Bool, changed: Bool) in
                    guard state.epoch == epoch else { return (false, false) }
                    let before = state.counters.recheckAt
                    state.counters.recordPremium()
                    state.softMisses = 0
                    return (true, state.counters.recheckAt != before)
                }
                guard update.accepted else { return }
                if update.changed { persistRecheck(nil) }
            case .noPremiumFormats:
                let update = counterState.withLock { state -> (changed: Bool, next: Date?) in
                    guard state.epoch == epoch else { return (false, nil) }
                    let before = state.counters.recheckAt
                    state.counters.recordMiss(at: .now)
                    return (state.counters.recheckAt != before, state.counters.recheckAt)
                }
                if update.changed { persistRecheck(update.next) }
            }
        } catch {
            Logger.playback.info("\(videoId, privacy: .private): Premium check failed: \(sentence(for: error), privacy: .public)")
        }
    }

    /// A refusal is kept only if the web client refuses too and `epoch` hasn't moved
    /// `itag` binds the plain-URL clients only, not the web client
    private func free(
        _ videoId: String, signedIn: Bool, quality: AudioQuality, itag: Int? = nil, keepingRefusalFrom epoch: Int? = nil,
        webAttempt: WebAttempt = .notTried, reopening: Bool = false, wantTracking: Bool = true
    ) async throws -> ResolvedStream {
        do {
            let ask = { @Sendable [music] in try await music.stream(videoId: videoId, quality: quality, itag: itag) }
            // A refresh needs another address even if the first request is still running
            guard let epoch, !reopening, itag == nil else { return try await ask() }
            let key = PlainRequest(account: epoch, videoId: videoId, quality: quality, signedIn: signedIn)
            return try await plainRequests.value(for: key, ask)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as YTMError where error.kind == .network {
            // The web client would get no answer either
            throw error
        } catch {
            var refusal = (error as? YTMError).flatMap { $0.kind == .unavailable ? $0 : nil }
            switch webAttempt {
            case .notTried where signedIn:
                do {
                    if case .stream(let stream) = try await fetchPremium(
                        videoId, epoch: counterState.withLock(\.epoch), anyFormat: true, maxKbps: quality.maxKbps,
                        wantTracking: wantTracking, reopening: reopening
                    ) {
                        Logger.playback.info("\(videoId, privacy: .private): no client gave a plain URL; playing through the web client")
                        return stream
                    }
                    refusal = nil
                } catch is CancellationError {
                    throw CancellationError()
                } catch let fallback {
                    if (fallback as? YTMError)?.kind != .unavailable { refusal = nil }
                    Logger.playback.debug("\(videoId, privacy: .private): web client fallback failed: \(sentence(for: fallback), privacy: .public)")
                }
            case .failed:
                // Web clients already failed for another reason, so don't cache a permanent refusal or ask twice
                refusal = nil
            case .notTried, .refused:
                break
            }
            if let refusal { refused.withLock { if $0.epoch == epoch { $0.insert(videoId, refusal) } } }
            throw error
        }
    }
}

/// Optional forwarding seam so `YTMusic` and tests receive tracking and fresh-script flags without changing `MusicService`
protocol PremiumStreamOptions: MusicService {
    func premiumStream(
        videoId: String, anyFormat: Bool, maxKbps: Int?, wantTracking: Bool, awaitFresh: Bool
    ) async throws -> PremiumOutcome
}

extension YTMusic: PremiumStreamOptions {}

private extension MusicService {
    func premiumStream(
        videoId: String, anyFormat: Bool, maxKbps: Int?, wantTracking: Bool, awaitFresh: Bool = false
    ) async throws -> PremiumOutcome {
        if let service = self as? any PremiumStreamOptions {
            return try await service.premiumStream(
                videoId: videoId, anyFormat: anyFormat, maxKbps: maxKbps,
                wantTracking: wantTracking, awaitFresh: awaitFresh
            )
        }
        return try await premiumStream(videoId: videoId, anyFormat: anyFormat, maxKbps: maxKbps)
    }
}
