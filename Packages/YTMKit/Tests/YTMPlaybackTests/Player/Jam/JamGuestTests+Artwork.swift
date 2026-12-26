import Testing
@testable import YTMCore
@testable import YTMPlayback

extension JamGuestTests {
    @Test func guestArtworkUsesLocalTracksAndOneLookupForMissingSongs() async {
        let rig = Rig()
        let a = first, b = second, c = "12345678901"
        let image = "https://i.ytimg.com/vi/\(a)/mqdefault.jpg"
        rig.music.set {
            $0.signedIn = true
            $0.premium[a] = true
            $0.jamTracks[a] = Track(id: a, title: "Album track", thumbnail: image)
            $0.jamTracks[b] = Track(id: b, title: "Another song", thumbnail: image + "?b")
        }
        _ = await started(rig)
        let rows = [entry(4, a), entry(5, b), entry(6, ""), entry(7, b), entry(8, c)]
        let connection = await join(rig, entries: rows)
        await follow(rig, state(playing: false))
        #expect(rig.player.stream?.isPremium == true)
        #expect(rig.player.jam?.thumbnail(for: rows[0]) == image)
        #expect(rig.player.jam?.thumbnail(for: rows[1]) == nil)
        await rig.player.loadJamArtwork()
        await rig.player.loadJamArtwork()
        #expect(rig.music.calls.filter { $0.hasPrefix("jam ") } == ["jam \(a)", "jam \(b) \(c)"])
        #expect(rig.player.jam?.thumbnail(for: rows[2]) == nil)
        #expect(rig.player.jam?.thumbnail(for: rows[3]) == image + "?b")
        #expect(!rig.player.isPlaying && connection.received.isEmpty)
        rig.player.receiveJamGuest(.queue(rev: 3, entries: [rows[1]]))
        #expect(rig.player.jam?.thumbnail(for: rows[0]) == nil)
        rig.player.jamGuest?.starts = JamStarts()
        rig.player.receiveJamGuest(state(5, rev: 3))
        #expect(rig.player.jamGuest?.lookup == nil && !rig.player.isLoadingJamSong)
        #expect(rig.player.current?.title == "Another song")
        #expect(!rig.music.calls.contains("jam \(b)"))
    }

    @Test func skippingKeepsThePlayerOpenUntilLocalChecksFinish() async {
        let rig = await started()
        let id = second
        let key = "jam \(id)"
        rig.music.set { $0.held.insert(key) }
        _ = await join(rig)
        #expect(!rig.player.isLoadingJamSong)
        #expect(!rig.player.canAutomix)
        await follow(rig, state(playing: false))
        rig.player.jamGuest?.starts = JamStarts()
        rig.player.receiveJamGuest(state(5))
        await rig.settle()
        #expect(rig.player.current == nil && rig.player.isLoadingJamSong)
        #expect(rig.audio.played.count == 1 && !rig.music.calls.contains("stream \(id)"))
        rig.music.release(key)
        await rig.player.jamGuest?.lookup?.value
        #expect(rig.player.current?.id == id && !rig.player.isLoadingJamSong)
    }

    @Test func replacingTheQueueDuringALookupKeepsThePlayerOpen() async {
        let rig = await started()
        let key = "jam \(first)"
        rig.music.set { $0.held.insert(key) }
        _ = await join(rig)
        rig.player.receiveJamGuest(state())
        await rig.settle()
        rig.player.receiveJamGuest(.queue(rev: 3, entries: [entry(5, second)]))
        #expect(rig.player.isLoadingJamSong)
        rig.music.release(key)
        await rig.player.jamGuest?.lookup?.value
        #expect(rig.player.isLoadingJamSong && rig.audio.played.isEmpty)
        rig.player.jamGuest?.starts = JamStarts()
        await follow(rig, state(5, rev: 3))
        #expect(!rig.player.isLoadingJamSong && rig.player.current?.id == second)
    }

    @Test func aCachedCoverCannotBypassTheAIFilter() async {
        let rig = await started()
        let id = first
        let key = "aiTag \(id)"
        rig.settings.value.blockAI = true
        rig.music.set {
            $0.aiTagged = [id]
            $0.held.insert(key)
        }
        _ = await join(rig)
        await rig.player.loadJamArtwork()
        #expect(rig.player.jam?.tracks[id] != nil)
        rig.player.receiveJamGuest(state())
        await rig.settle()
        #expect(rig.music.calls.contains(key) && rig.player.isLoadingJamSong)
        rig.music.release(key)
        await rig.player.jamGuest?.lookup?.value
        #expect(rig.player.jam?.sittingOut == true && !rig.player.isLoadingJamSong)
        #expect(rig.player.current == nil && rig.audio.played.isEmpty)
    }

    @Test func guestArtworkIgnoresPrivateBlockedAndUnrelatedResults() async {
        let rig = await started()
        let a = first, b = second, c = "12345678901"
        rig.settings.value.explicitFilter = .skip
        rig.music.set {
            $0.jamTracks[a] = Track(id: a, title: "Private", thumbnail: "private", isUpload: true)
            $0.jamTracks[b] = Track(id: b, title: "Blocked", thumbnail: "blocked", isExplicit: true)
            $0.jamTracks[c] = Track(id: "unrequested", title: "Wrong song", thumbnail: "wrong")
        }
        _ = await join(rig, entries: [entry(4, a), entry(5, b), entry(6, c)])
        await rig.player.loadJamArtwork()
        #expect(rig.player.jam?.tracks.isEmpty == true)
        #expect(rig.audio.played.isEmpty)
    }

    @Test func lateArtworkCannotReachAnotherJamWithTheSameSong() async {
        let rig = await started()
        let key = "jam \(first)"
        rig.music.set { $0.held.insert(key) }
        let rows = [entry(4, first)]
        _ = await join(rig, entries: rows)
        let lookup = Task { await rig.player.loadJamArtwork() }
        await rig.settle()
        #expect(rig.music.calls.contains(key))
        rig.player.leaveJam()
        _ = await join(rig, entries: rows)
        rig.music.release(key)
        await lookup.value
        #expect(rig.player.jam?.tracks.isEmpty == true)
    }

    @Test func pausingDuringALookupKeepsTheCoverWithoutStartingAudio() async {
        for id in [first, second] {
            let rig = await started()
            let key = "jam \(id)"
            rig.music.set {
                $0.jamTracks[id] = Track(id: id, title: "Song", thumbnail: "cover")
                $0.held.insert(key)
            }
            _ = await join(rig)
            rig.player.receiveJamGuest(state())
            if id == second {
                await rig.player.jamGuest?.lookup?.value
                await rig.settle()
                await rig.soundStarts()
            }
            await rig.settle()
            #expect(rig.music.calls.contains(key))
            rig.player.setPaused(true)
            let lookup = rig.player.jamGuest?.lookup ?? rig.player.jamGuest?.preparing
            rig.music.release(key)
            await lookup?.value
            await rig.player.loadJamArtwork()
            #expect(!rig.player.isPlaying && rig.player.jam?.tracks[id]?.thumbnail == "cover")
            #expect(rig.music.calls.filter { $0 == key }.count == 1)
            #expect(!rig.music.calls.contains("stream \(id)"))
        }
    }

    @Test func replacingTheQueueCannotFetchUnlimitedArtwork() async {
        let rig = await started()
        _ = await join(rig, entries: [])
        for rev in 3...5 {
            let rows = (0..<JamMessage.queueLimit).map { index in
                entry(UInt32(index), String(10_000_000_000 + rev * JamMessage.queueLimit + index))
            }
            rig.player.receiveJamGuest(.queue(rev: UInt32(rev), entries: rows))
            await rig.player.loadJamArtwork()
        }
        #expect(rig.music.calls.filter { $0.hasPrefix("jam ") }.count == 2)
        #expect(rig.player.jam?.tracks.isEmpty == true)
    }
}
