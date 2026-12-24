import Foundation
import os
import Synchronization

/// The free path asks clients YouTube hands plain URLs to, so playing needs no player script, trying the next only
/// once the one before fails or stalls, as YouTube tends to break one at a time
struct StreamResolver: Sendable {
    let innerTube: InnerTube
    /// Holds the player script the token path unscrambles with
    var store: FileStore = .shared

    private static let log = Logger(subsystem: "Lily", category: "Streams")

    private struct State: Sendable {
        /// Clients whose URLs googlevideo cuts off here, refused longest ago first, kept for the session
        var cutOffClients: [String] = []
        /// Clients whose `player` request failed for a song a later client then played, demoted for `demotedFor`
        var failedClients: [String: ContinuousClock.Instant] = [:]
        /// When the token path played after every open client failed, asked first for `demotedFor`
        var tokenFirstSince: ContinuousClock.Instant?
    }

    private static let state = Mutex(State())
    static let demotedFor: Duration = .seconds(10 * 60)

    /// Whether every client asked before the token path is cut off once `client` newly is, so songs need tokens
    @discardableResult
    static func cutOff(client: String) -> Bool {
        guard ClientProfile.plainStreamClients.contains(where: { $0.name == client }),
              let cut = state.withLock({ mark(&$0.cutOffClients, client) ? $0.cutOffClients : nil }) else { return false }
        log.warning("\(client, privacy: .public) streams are cut off here, asking other clients first from now on")
        return split(ClientProfile.plainStreamClients, cut: cut).open.isEmpty
    }

    /// Moves `client` to the back of `cut`, returning whether it is new there
    static func mark(_ cut: inout [String], _ client: String) -> Bool {
        let new = !cut.contains(client)
        cut.removeAll { $0 == client }
        cut.append(client)
        return new
    }

    /// The clients not cut off, then those that are, refused longest ago first, and within open ones any that failed
    /// within `demotedFor` go last, failed longest ago first
    static func clients(
        cut: [String], failed: [String: ContinuousClock.Instant] = [:], at now: ContinuousClock.Instant = .now
    ) -> [ClientProfile] {
        let all = ClientProfile.plainStreamClients
        let open = all.filter { !cut.contains($0.name) }
        let demoted = { (client: ClientProfile) in failed[client.name].flatMap { now - $0 < Self.demotedFor ? $0 : nil } }
        let sunk = open.compactMap { client in demoted(client).map { (client, $0) } }.sorted { $0.1 < $1.1 }.map(\.0)
        return open.filter { demoted($0) == nil } + sunk + cut.compactMap { name in all.first { $0.name == name } }
    }

    /// After a pass that `played` with one client, the ones whose request failed or was outrun are demoted and it is
    /// not, while a pass where all fail says nothing of any one client
    static func record(_ failed: inout [String: ContinuousClock.Instant], failing: [String], played: String, at now: ContinuousClock.Instant) {
        failed = failed.filter { now - $0.value < demotedFor }
        for name in failing { failed[name] = now }
        failed[played] = nil
    }

    /// YouTube sometimes bot-checks a visitor ID, so when every client fails they are asked once more with a fresh one,
    /// kept only if it works
    func resolve(videoId: String, maxKbps: Int?, itag: Int? = nil) async throws -> ResolvedStream {
        let visitor = try await innerTube.visitorData()
        do {
            return try await resolveWithClients(videoId: videoId, maxKbps: maxKbps, itag: itag, visitorData: visitor)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error where !Self.freshVisitorMayHelp(error) {
            throw error
        } catch {
            let fresh = try await innerTube.candidateVisitorData(replacing: visitor)
            let stream = try await resolveWithClients(videoId: videoId, maxKbps: maxKbps, itag: itag, visitorData: fresh)
            await innerTube.adoptVisitorData(fresh, replacing: visitor)
            return stream
        }
    }

    /// A fresh visitor ID can't fix no answer or a lasting refusal
    static func freshVisitorMayHelp(_ error: any Error) -> Bool {
        guard let error = error as? YTMError else { return true }
        return error.kind != .network && error.kind != .unavailable
    }

    private func resolveWithClients(
        videoId: String, maxKbps: Int?, itag: Int?, visitorData: String
    ) async throws -> ResolvedStream {
        let now = ContinuousClock.now
        let snapshot = Self.state.withLock { $0 }
        let clients = Self.clients(cut: snapshot.cutOffClients, failed: snapshot.failedClients, at: now)
        let tokens = TokenStreams(innerTube: innerTube, store: store)
        let tokenFirst = snapshot.tokenFirstSince.map { now - $0 < Self.demotedFor } ?? false
        let (open, later) = Self.split(clients, cut: snapshot.cutOffClients)
        return try await Self.inStages(
            open: open, later: later, tokenFirst: tokenFirst,
            asking: { clients in
                let (stream, failing) = try await Self.firstStream(of: clients, maxKbps: maxKbps, itag: itag) { client in
                    try await player(videoId: videoId, as: client, visitorData: visitorData)
                }
                if let failing, let played = stream.client {
                    Self.state.withLock { Self.record(&$0.failedClients, failing: failing, played: played, at: .now) }
                }
                return stream
            },
            token: { try await tokens.resolve(videoId: videoId, maxKbps: maxKbps, itag: itag, visitorData: visitorData) }
        )
    }

    /// Lesser and cut-off clients go after the token path, in the order `clients` gives, which has cut-off ones last
    static func split(_ clients: [ClientProfile], cut: [String]) -> (open: [ClientProfile], later: [ClientProfile]) {
        let later = { (client: ClientProfile) in cut.contains(client.name) || ClientProfile.lesserStreamClients.contains(client) }
        return (clients.filter { !later($0) }, clients.filter(later))
    }

    /// Open clients, the token path, then `later` ones, lesser or cut off, which would cost quality or stall a megabyte in
    /// Even a refusal asks the token path, one client's word being too little, `tokenFirst` asks it before the open clients
    static func inStages(
        open: [ClientProfile], later: [ClientProfile], tokenFirst: Bool = false,
        asking: ([ClientProfile]) async throws -> ResolvedStream,
        token: () async throws -> ResolvedStream
    ) async throws -> ResolvedStream {
        var errors: [any Error] = []
        var tokenInternalFailure = false
        func askOpen() async throws -> ResolvedStream? {
            guard !open.isEmpty else { return nil }
            do {
                return try await asking(open)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as YTMError where error.kind == .network {
                throw error
            } catch {
                errors.append(error)
                return nil
            }
        }
        if !tokenFirst, let stream = try await askOpen() { return stream }
        do {
            let stream = try await token()
            if !tokenFirst, !open.isEmpty { state.withLock { $0.tokenFirstSince = .now } }
            return stream
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // Internal token or player-script failures never asked YouTube, so they don't overrule unanimous refusals
            if let ytm = error as? YTMError, ytm != .playerUnprepared {
                errors.append(ytm)
            } else {
                tokenInternalFailure = true
            }
            log.info("Token path failed, \(reason(error), privacy: .public)")
        }
        if tokenFirst, let stream = try await askOpen() {
            state.withLock { $0.tokenFirstSince = nil }
            return stream
        }
        if !later.isEmpty {
            do {
                return try await asking(later)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                errors.append(error)
            }
        }
        if tokenInternalFailure, errors.isEmpty || errors.allSatisfy({ ($0 as? YTMError)?.kind == .network }) {
            errors.append(noAudio)
        }
        throw failure(aboutTheSong(errors))
    }

    /// Why without the error itself, as a URLError's description carries its URL
    static func reason(_ error: any Error) -> String {
        switch error {
        case let error as URLError: "URLError \(error.code.rawValue)"
        case let error as YTMError: "\(error.kind)"
        case let error as BotGuardFailure: "\(error)"
        default: String(describing: type(of: error))
        }
    }

    /// How long the newest client asked may stay silent before the next is asked too
    static let hedgeAfter: Duration = .seconds(1)

    /// The first playable answer, the rest cancelled, the next client asked once the newest fails, refuses or stalls
    /// Errors keep client order, a failed or outrun request counts against its client, nil if the first played and none failed
    static func firstStream(
        of clients: [ClientProfile], maxKbps: Int?, itag: Int?, hedgeAfter: Duration = Self.hedgeAfter,
        ask: @escaping @Sendable (ClientProfile) async throws -> JSON
    ) async throws -> (ResolvedStream, failing: [String]?) {
        enum Event: Sendable {
            case answered(Int, Result<ResolvedStream, any Error>, requestFailed: Bool)
            case silent(Int)
        }
        // By client, nil until it fails or refuses
        var misses = [(error: any Error, requestFailed: Bool)?](repeating: nil, count: clients.count)
        return try await withThrowingTaskGroup(of: Event.self) { group in
            var asked = 0
            var answered = 0
            var askNext = true
            while true {
                if askNext, asked < clients.count {
                    let (index, client) = (asked, clients[asked])
                    group.addTask {
                        let json: JSON
                        do {
                            json = try await ask(client)
                        } catch {
                            return .answered(index, .failure(error), requestFailed: true)
                        }
                        return .answered(index, Result { try stream(in: json, from: client, maxKbps: maxKbps, itag: itag) }, requestFailed: false)
                    }
                    // The last client has none to hedge to
                    if index + 1 < clients.count {
                        group.addTask {
                            try? await Task.sleep(for: hedgeAfter)
                            return .silent(index)
                        }
                    }
                    asked += 1
                }
                guard answered < asked, let event = try await group.next() else { break }
                try Task.checkCancellation()
                switch event {
                case .silent(let index):
                    askNext = index == asked - 1
                case .answered(let winner, .success(let stream), _):
                    group.cancelAll()
                    // Unanswered before the winner means outrun
                    let failing = clients.indices.filter { misses[$0]?.requestFailed ?? ($0 < winner) }
                    return (stream, winner == 0 && failing.isEmpty ? nil : failing.map { clients[$0].name })
                case .answered(let index, .failure(let error), let requestFailed):
                    misses[index] = (error, requestFailed)
                    answered += 1
                    askNext = index == asked - 1
                }
            }
            throw failure(aboutTheSong(misses.compactMap { $0?.error }))
        }
    }

    /// An answer beats a failed connection, lasting only if every client refuses as one may play what another won't
    static func failure(_ errors: [any Error]) -> any Error {
        guard let chosen = errors.first(where: { ($0 as? YTMError)?.kind != .network }) ?? errors.first else { return noAudio }
        guard let refusal = chosen as? YTMError, refusal.kind == .unavailable,
              !errors.allSatisfy({ ($0 as? YTMError)?.kind == .unavailable }) else { return chosen }
        return YTMError(.unplayable, refusal.message)
    }

    /// Without any 400, which turns the client away and says nothing of the song, unless no other client answered
    static func aboutTheSong(_ errors: [any Error]) -> [any Error] {
        let rest = errors.filter { ($0 as? YTMError)?.status != 400 }
        return rest.contains { ($0 as? YTMError)?.kind != .network } ? rest : errors
    }

    func resolve(
        videoId: String, as client: ClientProfile, maxKbps: Int?, itag: Int? = nil, visitorData: String? = nil
    ) async throws -> ResolvedStream {
        try Self.stream(in: await player(videoId: videoId, as: client, visitorData: visitorData), from: client, maxKbps: maxKbps, itag: itag)
    }

    private static func stream(in json: JSON, from client: ClientProfile, maxKbps: Int?, itag: Int?) throws -> ResolvedStream {
        var stream = try stream(in: json, userAgent: client.userAgent, maxKbps: maxKbps, itag: itag)
        stream.client = client.name
        return stream
    }

    /// Asked signed out, with `visitorData` or else the saved visitor ID
    func player(videoId: String, as client: ClientProfile, visitorData: String? = nil) async throws -> JSON {
        // Not retried, because the next client is the retry, so a broken one costs a request rather than the song
        try await innerTube.post(
            "player",
            body: ["videoId": videoId, "contentCheckOk": true, "racyCheckOk": true],
            client: client,
            authenticated: false,
            visitorData: visitorData,
            retries: 0,
            fieldMask: PlayerResponse.plainFieldMask,
            locale: .english
        )
    }

    /// Fetches loudness alone without the format list, for local files missing ReplayGain tags
    func loudness(videoId: String) async throws -> Double? {
        let visitor = try await innerTube.visitorData()
        let client = Self.clients(cut: [], failed: Self.state.withLock { $0.failedClients }).first ?? .visionOS
        let json = try await innerTube.post(
            "player",
            body: ["videoId": videoId, "contentCheckOk": true, "racyCheckOk": true],
            client: client,
            authenticated: false,
            visitorData: visitor,
            retries: 0,
            fieldMask: PlayerResponse.loudnessFieldMask,
            locale: .english
        )
        let audio = json["playerConfig", "audioConfig"]
        guard let db = audio["loudnessDb"].double else { return nil }
        let shift = audio["loudnessTargetLkfs"].double.map { $0 + 14 } ?? 0
        return db + shift
    }

    /// The best plain-URL stream, or with `itag`, that one. A client that answers with scrambled URLs only has none.
    static func stream(in json: JSON, userAgent: String, maxKbps: Int?, itag: Int? = nil) throws -> ResolvedStream {
        let response = try PlayerResponse(json: json)
        let chosen = if let itag {
            sameFormat(response.formats, itag: itag) { $0.url != nil }
        } else {
            bestAudio(response.formats, maxKbps: maxKbps, keep: { $0.url != nil })
        }
        guard let format = chosen,
              let url = format.url.flatMap(URL.init(string:)), HTTP.isStream(url)
        else { throw noAudio }
        return makeStream(format, url: url, userAgent: userAgent, response: response, isPremium: false)
    }

    static let noAudio = YTMError(.unplayable, String(localized: "YouTube offered no audio the app can play."))
}

extension YTMusic {
    /// Loudness alone, without fetching stream formats, for local files missing ReplayGain tags
    @concurrent
    package func loudness(videoId: String) async throws -> Double? {
        try await StreamResolver(innerTube: innerTube, store: store).loudness(videoId: videoId)
    }
}
