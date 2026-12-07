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
    /// Cool-off after Premium keeps failing, and between background checks of an account taken as without Premium.
    static let backoff = Duration.seconds(10 * 60)
    static let maxErrors = 3

    private(set) var status: PremiumStatus
    /// Songs in a row that offered no Premium formats.
    private var misses = 0
    /// Premium requests in a row that failed outright.
    private var errors = 0
    private var pausedUntil: ContinuousClock.Instant?
    /// A run of music videos, which never have Premium formats, can mistake a Premium account for one, hence the
    /// recheck. Unset: checked on the first song.
    var recheckAt: ContinuousClock.Instant?

    /// `known`: the account has been served Premium formats before; `none`: it was last taken as without Premium.
    init(known: Bool, none: Bool) {
        status = known ? .premium : none ? .notPremium : .unknown
    }

    /// Whether to go straight to the free stream.
    func skipped(at now: ContinuousClock.Instant) -> Bool {
        status == .notPremium || pausedUntil.map { now < $0 } == true
    }

    /// Claims the background check when due, so only one runs.
    mutating func takeRecheck(at now: ContinuousClock.Instant) -> Bool {
        guard status == .notPremium, recheckAt.map({ now >= $0 }) ?? true else { return false }
        recheckAt = now + Self.backoff
        return true
    }

    mutating func recordPremium() {
        status = .premium
        misses = 0
        errors = 0
    }

    mutating func recordMiss(at now: ContinuousClock.Instant) {
        misses += 1
        if misses >= (status == .premium ? Self.lapsedAfter : Self.notPremiumAfter) {
            status = .notPremium
            recheckAt = now + Self.backoff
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
    private let music: any MusicService
    private let counters = Mutex(PremiumCounters(known: false, none: false))
    private let refused = Mutex(RefusedSongs())

    init(music: any MusicService) {
        self.music = music
    }

    var status: PremiumStatus { counters.withLock(\.status) }

    func sabrFetch(for stream: ResolvedStream) -> AudioItem.Fetch? {
        music.sabrFetch(for: stream)
    }

    func seed(known: Bool, none: Bool) {
        counters.withLock { $0 = PremiumCounters(known: known, none: none) }
    }

    /// For another account, which YouTube may refuse less
    func reset() {
        seed(known: false, none: false)
        refused.withLock { $0.clear() }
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
        reopening: Bool = false
    ) async throws -> ResolvedStream {
        if upload { return try await uploaded(videoId, signedIn: signedIn, quality: quality) }
        let (refusal, epoch) = refused.withLock { ($0.refusal(of: videoId), $0.epoch) }
        if let refusal { throw refusal }
        var webRefused = false
        // Whether the Premium path answered, so a copy kept of this has nothing better to wait for
        var premiumPath = false
        if wantPremium {
            if !counters.withLock({ $0.skipped(at: .now) }) {
                switch try await premium(videoId, counting: counting, reopening: reopening, webRefused: &webRefused) {
                case .stream(var stream):
                    stream.asked = StreamAsk(quality: quality, premiumPath: true)
                    return stream
                case .noPremiumFormats: premiumPath = true
                case nil: break
                }
            } else if counting, counters.withLock({ $0.takeRecheck(at: .now) }) {
                // Checked off the playback path: this song plays the free stream at once, and the next one gets
                // Premium if it is back.
                Task { [self] in await recheck(videoId) }
            }
        }
        var stream = try await free(videoId, signedIn: signedIn, quality: quality, keepingRefusalFrom: epoch, webRefused: webRefused)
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
        Logger.playback.info("\(videoId, privacy: .public): stream refused partway; asking for a fresh URL")
        if upload {
            // Same player script as Premium URLs
            await music.suspectPremiumPlayer()
            return try await uploaded(videoId, signedIn: signedIn, quality: quality)
        }
        if let cutOff { await music.cutOffStreams(of: cutOff) }
        guard wasPremium else { return try await free(videoId, signedIn: signedIn, quality: quality, itag: itag) }
        await music.suspectPremiumPlayer()
        guard signedIn, case .stream(let stream) = try await music.premiumStream(videoId: videoId, anyFormat: false, maxKbps: nil) else {
            throw YTMError(.unplayable, String(localized: "The Premium stream couldn't be had again."))
        }
        return stream
    }

    /// Nil when the path failed. A known Premium account takes any format from the same answer, which saves asking
    /// the free clients.
    private func premium(_ videoId: String, counting: Bool, reopening: Bool, webRefused: inout Bool) async throws -> PremiumOutcome? {
        let known = status == .premium
        do {
            let outcome = try await music.premiumStream(videoId: videoId, anyFormat: known, maxKbps: nil)
            switch outcome {
            case .stream(let stream):
                if counting { counters.withLock { stream.isPremium ? $0.recordPremium() : $0.recordMiss(at: .now) } }
            case .noPremiumFormats:
                if counting { counters.withLock { $0.recordMiss(at: .now) } }
            }
            return outcome
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as YTMError where error == .playerUnprepared {
            // Not the account's fault, so not counted.
            Logger.playback.info("\(videoId, privacy: .public): could not prepare the player; using the free stream")
        } catch let error as YTMError where error.kind == .unavailable {
            // The song's fault, not the account's or the player script's
            Logger.playback.info("\(videoId, privacy: .public): Premium path refused it: \(error.message, privacy: .public)")
            webRefused = true
        } catch let error as YTMError where counting && error.kind == .network {
            // No answer says nothing of Premium and the free clients would get none either, so a cached copy plays,
            // a download still asks them as the web client alone may be slow
            throw error
        } catch {
            Logger.playback.info("\(videoId, privacy: .public): Premium path failed, using the free stream: \(sentence(for: error), privacy: .public)")
            if counting, !reopening {
                await music.suspectPremiumPlayer()
                if counters.withLock({ $0.recordError(at: .now) }) {
                    Logger.playback.info("Premium requests keep failing; using free streams for 10 minutes")
                }
            }
        }
        return nil
    }

    /// Private, so signed-in client only, and never Premium so none retries free
    private func uploaded(_ videoId: String, signedIn: Bool, quality: AudioQuality) async throws -> ResolvedStream {
        guard signedIn else { throw YTMError(.notSignedIn, String(localized: "Sign in to play your uploads.")) }
        guard case .stream(var stream) = try await music.premiumStream(videoId: videoId, anyFormat: true, maxKbps: quality.maxKbps) else {
            throw YTMError(.unplayable, String(localized: "YouTube offered no audio the app can play."))
        }
        stream.isPremium = false
        return stream
    }

    private func recheck(_ videoId: String) async {
        do {
            switch try await music.premiumStream(videoId: videoId, anyFormat: false, maxKbps: nil) {
            case .stream: counters.withLock { $0.recordPremium() }
            case .noPremiumFormats: counters.withLock { $0.recordMiss(at: .now) }
            }
        } catch {
            Logger.playback.info("\(videoId, privacy: .public): Premium check failed: \(sentence(for: error), privacy: .public)")
        }
    }

    /// A refusal is kept only if the web client refuses too and `epoch` hasn't moved
    /// `itag` binds the plain-URL clients only, not the web client
    private func free(
        _ videoId: String, signedIn: Bool, quality: AudioQuality, itag: Int? = nil, keepingRefusalFrom epoch: Int? = nil,
        webRefused: Bool = false
    ) async throws -> ResolvedStream {
        do {
            return try await music.stream(videoId: videoId, quality: quality, itag: itag)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as YTMError where error.kind == .network {
            // The web client would get no answer either
            throw error
        } catch {
            var refusal = (error as? YTMError).flatMap { $0.kind == .unavailable ? $0 : nil }
            if signedIn, !webRefused {
                do {
                    if case .stream(let stream) = try await music.premiumStream(videoId: videoId, anyFormat: true, maxKbps: quality.maxKbps) {
                        Logger.playback.info("\(videoId, privacy: .public): no client gave a plain URL; playing through the web client")
                        return stream
                    }
                    refusal = nil
                } catch is CancellationError {
                    throw CancellationError()
                } catch let fallback {
                    if (fallback as? YTMError)?.kind != .unavailable { refusal = nil }
                    Logger.playback.debug("\(videoId, privacy: .public): web client fallback failed: \(sentence(for: fallback), privacy: .public)")
                }
            }
            if let refusal { refused.withLock { if $0.epoch == epoch { $0.insert(videoId, refusal) } } }
            throw error
        }
    }
}
