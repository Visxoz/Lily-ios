import Foundation
import Network
import Synchronization
import Testing
@testable import YTMCore

@Suite struct CastTests {
    @Test func framesAsCastV2Does() {
        let message = CastMessage(source: "s", destination: "d", namespace: "n", payload: "p")
        let body: [UInt8] = [0x08, 0x00, 0x12, 0x01, 0x73, 0x1A, 0x01, 0x64, 0x22, 0x01, 0x6E, 0x28, 0x00, 0x32, 0x01, 0x70]
        #expect([UInt8](message.framed) == [0, 0, 0, 16] + body, "big-endian length, then version and type sent though zero")
    }

    @Test func readsBackWhatItFrames() throws {
        let message = CastMessage(destination: "web-5", namespace: CastMessage.Namespace.media, payload: #"{"type":"PLAY","title":"Café"}"#)
        let framed = [UInt8](message.framed)
        let length = try #require(CastMessage.length(ofHeader: framed.prefix(4)))
        #expect(length == framed.count - 4)
        #expect(CastMessage(body: framed[4...]) == message, "from a slice part way in")
        #expect(message.source == CastMessage.sender)
    }

    @Test func refusesHeadersNoReceiverSends() {
        #expect(CastMessage.length(ofHeader: [0, 0, 0, 0]) == nil, "empty")
        #expect(CastMessage.length(ofHeader: [0, 1, 0, 1]) == nil, "past 64 KiB")
        #expect(CastMessage.length(ofHeader: [0, 1, 0, 0]) == CastMessage.maxLength)
        #expect(CastMessage.length(ofHeader: [0, 0, 1]) == nil, "short")
    }

    @Test func skipsBinaryAndBrokenMessages() {
        let binary = Protobuf.field(1, Int64(0)) + Protobuf.field(2, Data("a".utf8)) + Protobuf.field(3, Data("b".utf8))
            + Protobuf.field(4, Data("c".utf8)) + Protobuf.field(5, Int64(1)) + Protobuf.field(7, Data([1, 2]))
        #expect(CastMessage(body: ArraySlice(binary)) == nil)
        #expect(CastMessage(body: [0x12, 0x05, 0x61]) == nil, "a length past the end")
    }

    @Test func readsMediaStatus() throws {
        let payload = #"""
        {"type":"MEDIA_STATUS","requestId":0,"status":[{"mediaSessionId":7,"playerState":"IDLE","idleReason":"FINISHED",
        "currentTime":201.5,"currentItemId":3,"media":{"contentId":"https://rr1---sn-x.googlevideo.com/videoplayback?id=1"}}]}
        """#
        let object = try #require(CastMessage(destination: "d", namespace: "n", payload: payload).object)
        let status = try #require(CastMediaStatus(object))
        #expect(status.session == 7)
        #expect(status.state == .idle && status.idleReason == .finished)
        #expect(status.position == 201.5)
        #expect(status.contentId == "https://rr1---sn-x.googlevideo.com/videoplayback?id=1")

        let bare = try #require(CastMessage(destination: "d", namespace: "n", payload: #"{"status":[{"mediaSessionId":1,"playerState":"PLAYING","currentTime":0}]}"#).object)
        let playing = try #require(CastMediaStatus(bare))
        #expect(playing.state == .playing && playing.idleReason == nil && playing.contentId == nil, "no media unless the item changed")
        #expect(CastMediaStatus(["status": [] as [Any]]) == nil, "nothing loaded")

        let far = try #require(CastMessage(destination: "d", namespace: "n", payload: #"{"status":[{"mediaSessionId":1,"playerState":"PLAYING","currentTime":1e20}]}"#).object)
        #expect(CastMediaStatus(far)?.position == 86_400, "past what an Int holds")
    }

    @Test func readsReceiverStatus() throws {
        let payload = #"""
        {"type":"RECEIVER_STATUS","status":{"applications":[{"appId":"CC1AD845","sessionId":"s-1","transportId":"web-4",
        "displayName":"Default Media Receiver"},{"appId":"E8C28D3C"}],"volume":{"level":0.25,"muted":true}}}
        """#
        let object = try #require(CastMessage(destination: "d", namespace: "n", payload: payload).object)
        let status = try #require(CastReceiverStatus(object))
        #expect(status.apps == [.init(id: "CC1AD845", session: "s-1", transport: "web-4")], "an app without a session is left out")
        #expect(status.volume == CastVolume(level: 0.25, muted: true))
    }

    @Test func castsOnlyPlainURLsReceiversPlay() throws {
        let track = Track(id: "aaaaaaaaaaa", title: "Song", duration: 200)
        let url = try #require(URL(string: "https://rr1---sn-x.googlevideo.com/videoplayback?id=1"))
        let opus = ResolvedStream(
            url: url, headers: [:], itag: 251, codec: .opus, contentLength: 1, bitrate: 1, duration: nil, loudnessDb: nil
        )
        let item = try #require(CastItem(track: track, stream: opus))
        let media = try #require(item.json()["media"] as? [String: Any])
        #expect(media["contentType"] as? String == "audio/webm")
        #expect(media["contentId"] as? String == url.absoluteString)
        #expect(media["duration"] as? Double == 200)

        var aac = opus
        aac.codec = .aac
        let mp4 = try #require(CastItem(track: track, stream: aac)?.json()["media"] as? [String: Any])
        #expect(mp4["contentType"] as? String == "audio/mp4")

        var sabr = opus
        sabr.sabr = SABRDetails(videoId: track.id, lastModified: 1, xtags: nil, config: Data(), durationMs: 1)
        #expect(CastItem(track: track, stream: sabr) == nil, "SABR has no plain URL")

        var elsewhere = opus
        elsewhere.url = try #require(URL(string: "https://example.com/a.webm"))
        #expect(CastItem(track: track, stream: elsewhere) == nil, "off the allowlist")

        var flac = opus
        flac.codec = .flac
        #expect(CastItem(track: track, stream: flac) == nil)
    }

    @Test func loadsPausedOnlyTheFirstSong() throws {
        let url = try #require(URL(string: "https://rr1---sn-x.googlevideo.com/videoplayback?id=1"))
        let stream = ResolvedStream(
            url: url, headers: [:], itag: 251, codec: .opus, contentLength: 1, bitrate: 1, duration: nil, loudnessDb: nil
        )
        let item = try #require(CastItem(track: Track(id: "aaaaaaaaaaa", title: "Song", duration: 200), stream: stream))
        let autoplay = { (playing: Bool) in
            (CastSession.queueLoad([item, item], from: 12, playing: playing)["items"] as? [[String: Any]])?.map { $0["autoplay"] as? Bool }
        }
        #expect(autoplay(false) == [false, true], "the rest play on as each ends")
        #expect(autoplay(true) == [true, true])
        let load = CastSession.queueLoad([item], from: 12, playing: true)
        #expect(load["type"] as? String == "QUEUE_LOAD" && load["currentTime"] as? Double == 12)
    }

    @Test func readsRefusalsByRequest() {
        let refusal = { (payload: String) in
            CastMessage(destination: "d", namespace: "n", payload: payload).object.flatMap { CastSession.refusedRequest(in: $0) }
        }
        #expect(refusal(#"{"type":"LOAD_FAILED","requestId":4}"#) == 4)
        #expect(refusal(#"{"type":"LOAD_CANCELLED","requestId":5}"#) == 5)
        #expect(refusal(#"{"type":"INVALID_REQUEST","requestId":6,"reason":"INVALID_COMMAND"}"#) == 6)
        #expect(refusal(#"{"type":"MEDIA_STATUS","requestId":7,"status":[]}"#) == nil, "not a refusal")
    }

    @Test func tellsARefusedJumpFromALoad() {
        #expect(CastSession.refusedJump(6, latest: (6, true)) == true)
        #expect(CastSession.refusedJump(6, latest: (6, false)) == false)
        #expect(CastSession.refusedJump(5, latest: (6, true)) == nil, "replaced on purpose")
        #expect(CastSession.refusedJump(6, latest: nil) == nil)
    }

    @Test func leavesTheReplacedMediaSessionBe() throws {
        func status(_ session: Int, _ state: String) throws -> CastMediaStatus {
            try #require(CastMediaStatus(["status": [["mediaSessionId": session, "playerState": state] as [String: Any]]]))
        }
        #expect(try !CastSession.adopts(status(4, "IDLE"), superseded: 4), "the song before ending late")
        #expect(try CastSession.adopts(status(5, "BUFFERING"), superseded: 4), "the new song")
        #expect(try CastSession.adopts(status(4, "PLAYING"), superseded: 4), "a receiver reusing the id")
        #expect(try CastSession.adopts(status(4, "IDLE"), superseded: nil))
    }

    @Test func teardownWaitReturnsPromptlyOnCompletionAndBoundsStalledConnections() async {
        let completed = await CastSession.waitForTeardown(timeout: .seconds(1)) { done in
            Task {
                try? await Task.sleep(for: .milliseconds(10))
                done()
            }
        }
        #expect(completed)

        let started = ContinuousClock.now
        let timedOut = await CastSession.waitForTeardown(timeout: .milliseconds(50)) { _ in }
        #expect(!timedOut)
        #expect(ContinuousClock.now - started >= .milliseconds(40))
    }

    @Test func teardownFromCancelledTaskStillEnqueuesAndWaitsWhenStoppingApp() async {
        // Far past what a slow run takes, so only running into it can use it up
        let timeout = Duration.seconds(30)
        // stoppingApp == true ignores caller cancellation so STOP and CLOSE still flush within the bound
        let enqueuedStopping = Mutex(false)
        let stoppingTask = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await CastSession.waitForTeardown(timeout: timeout, ignoreCancellation: true) { done in
                enqueuedStopping.withLock { $0 = true }
                Task.detached {
                    try? await Task.sleep(for: .milliseconds(25))
                    done()
                }
            }
        }
        let flushed = await stoppingTask.value
        let didEnqueueStopping = enqueuedStopping.withLock { $0 }
        #expect(didEnqueueStopping)
        #expect(flushed, "stoppingApp teardown must wait out the flush even from a cancelled task")

        // stoppingApp == false still enqueues frames before exiting promptly on cancellation
        let enqueuedPassive = Mutex(false)
        let passiveTask = Task { () -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return await CastSession.waitForTeardown(timeout: timeout, ignoreCancellation: false) { _ in
                enqueuedPassive.withLock { $0 = true }
            }
        }
        let passiveStarted = ContinuousClock.now
        let passiveResult = await passiveTask.value
        let didEnqueuePassive = enqueuedPassive.withLock { $0 }
        #expect(didEnqueuePassive)
        #expect(!passiveResult)
        #expect(ContinuousClock.now - passiveStarted < timeout)
    }

    @Test func closedSessionRefusesCommandsWithoutHangingInAsked() async {
        let connection = NWConnection(host: .ipv4(.loopback), port: 8009, using: .tcp)
        let session = CastSession(connection, rejoining: nil)
        // Populate transport and mediaSession so commands would otherwise enqueue requests and wait in asked
        let receiverStatus = CastMessage(
            source: CastMessage.receiver, destination: CastMessage.sender,
            namespace: CastMessage.Namespace.receiver,
            payload: #"{"type":"RECEIVER_STATUS","status":{"applications":[{"appId":"CC1AD845","sessionId":"s-1","transportId":"web-1"}]}}"#
        )
        let mediaStatus = CastMessage(
            source: "web-1", destination: CastMessage.sender,
            namespace: CastMessage.Namespace.media,
            payload: #"{"type":"MEDIA_STATUS","status":[{"mediaSessionId":4,"playerState":"PLAYING","currentTime":0}]}"#
        )
        await session.handle(receiverStatus)
        await session.handle(mediaStatus)
        await session.close(stoppingApp: false)

        let started = ContinuousClock.now
        let ids = await session.itemIDs()
        #expect(ids == nil)
        #expect(ContinuousClock.now - started < .milliseconds(500), "itemIDs on a closed session must not hang until replyWait")
        #expect(await session.append([]) == false)
        #expect(await session.remove([1]) == false)
        #expect(await session.jump(to: 1, from: 0) == false)
        await session.setVolume(CastVolume(level: 0.5, muted: false))
    }
}
