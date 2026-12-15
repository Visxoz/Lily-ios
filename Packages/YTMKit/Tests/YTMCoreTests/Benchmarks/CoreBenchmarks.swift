import Foundation
import Testing
@testable import YTMCore

@Suite(.serialized) struct CoreBenchmarks: StubbedSuite {
    static let stub = StubLog()

    @Test func jsonHomeFeedParse() throws {
        let data = try BenchFixtures.homeFeedJSON(shelves: 8, itemsPerShelf: 20)
        let report = try CoreBench.run("json_home_feed_parse", samples: 25, batch: 2, unit: "page") {
            let parsed = try JSON(data: data)
            let page = try HomeFeed.firstPage(parsed)
            return UInt64(page.sections.count &+ (page.next?.count ?? 0))
        }
        #expect(report.digest > 0)
    }

    @Test func jsonPlaylist500Tracks() throws {
        let data = try BenchFixtures.playlistTracksJSON(count: CoreBench.full ? 500 : 50)
        let json = try JSON(data: data)
        let items = json["items"].array
        let report = CoreBench.run("json_playlist_500_tracks", samples: 25, batch: 2, unit: "list") {
            let tracks = Renderers.tracks(items)
            return UInt64(tracks.count &+ (tracks.first?.title.count ?? 0))
        }
        #expect(report.digest > 0)
    }

    @Test func lrcEnhancedWordStamps() throws {
        let text = BenchFixtures.enhancedLRC(lines: 120, wordsPerLine: 10)
        let report = CoreBench.run("lrc_enhanced_word_stamps", samples: 25, batch: 5, unit: "song") {
            let lyrics = LRC.lyrics(text, source: "Bench")
            return UInt64((lyrics?.lines.count ?? 0) &+ (lyrics?.words.count ?? 0))
        }
        #expect(report.digest > 0)
    }

    @Test func captionsJson3Parse() throws {
        let data = try BenchFixtures.captionsJSON3(events: 300)
        let report = CoreBench.run("captions_json3_parse", samples: 25, batch: 5, unit: "track") {
            let lyrics = Captions.lyrics(data)
            return UInt64(lyrics?.lines.count ?? 0)
        }
        #expect(report.digest > 0)
    }

    @Test func lyricsMatchAndUncensor() {
        let (censored, donors) = BenchFixtures.censoredLyricsPair(lines: 100)
        let report = CoreBench.run("lyrics_match_and_uncensor", samples: 21, batch: 2, unit: "song") {
            let filled = censored.uncensored(from: donors)
            return UInt64(filled.refills.count &+ filled.lines.count)
        }
        #expect(report.digest > 0)
    }

    @Test func replayAllTimeAndDaysAggregation() throws {
        let (stats, range90) = try BenchFixtures.replayDataset()
        let allTime = CoreBench.run("replay_alltime_summary", samples: 21, batch: 5, unit: "summary") {
            let summary = stats.summary(of: .allTime, top: 20)
            return UInt64(summary.plays &+ summary.minutes &+ summary.songs.count &+ summary.artists.count)
        }
        let days = CoreBench.run("replay_days_90_summary", samples: 21, batch: 10, unit: "summary") {
            let summary = stats.summary(of: .days(range90), top: 20)
            return UInt64(summary.plays &+ summary.minutes &+ summary.songs.count)
        }
        #expect(allTime.digest > 0 && days.digest > 0)
    }

    @Test func rowSearchColdAndWarm2000() async throws {
        // Full 2,000-track corpus when benchmarking, scaled down in smoke mode so routine `swift test` stays fast
        let sections = BenchFixtures.mixedScriptSections(count: CoreBench.full ? 2_000 : 100)
        let query = try #require(RowQuery("midnight synth"))
        let cold = await CoreBench.runAsync("rowsearch_cold_index_2000", warmup: 2, samples: 11, batch: 1, unit: "index") {
            let search = RowSearch()
            let found = await search.matches(query, in: sections)
            return UInt64(found?.rows(0, in: sections).count ?? 0)
        }
        let warmSearch = RowSearch()
        let first = await warmSearch.matches(query, in: sections)
        let queries = try ["midnight", "synth", "daft", "tokyo", "cafe", "zemfira", "album 42", "track 199", "remix", "night"]
            .map { try #require(RowQuery($0)) }
        let warm = await CoreBench.runAsync("rowsearch_warm_query_2000", warmup: 3, samples: 21, batch: 5, unit: "query10") {
            var total = 0
            for q in queries {
                total &+= await warmSearch.matches(q, in: sections)?.rows(0, in: sections).count ?? 0
            }
            return UInt64(total)
        }
        let scripts = try ["Земфира", "東京", "ミッド", "ночь", "Дафт", "愛", "あ", "Прости", "東京 love", "서울"]
            .map { try #require(RowQuery($0)) }
        let mixed = await CoreBench.runAsync("rowsearch_warm_mixed_script_2000", samples: 21, unit: "query10") {
            var total = 0
            for q in scripts {
                total &+= await warmSearch.matches(q, in: sections)?.rows(0, in: sections).count ?? 0
            }
            return UInt64(total)
        }
        let matched = try #require(first)
        let diff = CoreBench.run("rowmatches_unchanged_diff_2000", samples: 25, batch: 20, unit: "check") {
            let rows = matched.rows(0, in: sections)
            let empty = matched.foundNone(in: sections) ? 1 : 0
            return UInt64(rows.count &+ empty)
        }
        #expect(cold.digest > 0 && warm.digest > 0 && mixed.digest > 0 && diff.digest > 0)
    }

    @Test func librarySort3000Tracks() {
        let tracks = BenchFixtures.tracks(count: CoreBench.full ? 3_000 : 120)
        let page = Page(sections: [.tracks(TrackSection(title: "Songs", tracks: tracks, mode: .section))])
        let sort = ListSort(id: "bench", by: .artist, reversed: false)
        let report = CoreBench.run("library_sort_3000_tracks", samples: 15, batch: 1, unit: "sort") {
            let sorted = page.sorted(sort)
            guard case .tracks(let shown)? = sorted.sections.first else { return 0 }
            return UInt64(shown.tracks.count &+ (shown.tracks.first?.title.count ?? 0))
        }
        #expect(report.digest > 0)
    }

    @Test func undoBulkPlaylistRemoval() throws {
        var tracks = BenchFixtures.tracks(count: CoreBench.full ? 5_000 : 100)
        for i in tracks.indices { tracks[i].setVideoId = "entry\(i)" }
        var header = PageHeader(title: "Playlist")
        header.count = tracks.count
        var page = Page(header: header, sections: [.tracks(TrackSection(title: "", tracks: tracks, mode: .section))])
        let ids = Set(stride(from: 0, to: tracks.count, by: 2).map { "entry\($0)" })
        let removed = page.takeEntries(ids)
        let taken = try #require(removed)
        let report = CoreBench.run("playlist_undo_half_5000", samples: 15, unit: "undo") {
            var copy = page
            let restored = copy.putEntries(taken) ?? 0
            return UInt64(restored + copy.headerTracks.count)
        }
        #expect(report.digest > 0)
        _ = page.putEntries(taken)
        #expect(page.headerTracks == tracks)
    }

    @Test func blockedHasCheck2000() {
        let tracks = BenchFixtures.tracks(count: CoreBench.full ? 2_000 : 120)
        let blocked = BenchFixtures.blockedPolicy()
        let report = CoreBench.run("blocked_has_2000_tracks", samples: 25, batch: 5, unit: "scan") {
            var hits = 0
            for track in tracks where blocked.has(track) { hits += 1 }
            return UInt64(hits)
        }
        #expect(report.digest > 0)
    }

    @Test func filterMixedScriptQueue2000() {
        let names = ["Artist", "Beyoncé", "東京", "Земфира", "Pond"]
        let artistCount = CoreBench.full ? 1_000 : 100
        let blockedCount = CoreBench.full ? 50 : 10
        let trackCount = CoreBench.full ? 2_000 : 200
        let spared = CoreBench.full ? 1_010 : 101
        let artists = (0..<artistCount).map { ArtistRef(id: "UC\($0)", name: "\(names[$0 % names.count]) \($0)") }
        let blocked = Blocked(artists: Array(artists.prefix(blockedCount)))
        let tracks = (0..<trackCount).map { Track(id: "t\($0)", title: "Song \($0)", artists: [artists[$0 % artists.count]]) }
        let report = CoreBench.run("filter_mixed_script_queue_2000", samples: 25, unit: "queue") {
            let kept = tracks.removingSongs(by: blocked, sparing: spared)
            return UInt64(kept.tracks.count + (kept.index ?? 0))
        }
        #expect(report.digest > 0)
    }

    @Test func lruCacheChurn1000() {
        let keyCount = CoreBench.full ? 2_000 : 200
        let limit = CoreBench.full ? 1_000 : 100
        let steps = CoreBench.full ? 10_000 : 500
        let keys = (0..<keyCount).map { "key_\($0)" }
        let report = CoreBench.run("lrucache_churn_10k", samples: 21, batch: 1, unit: "10k_ops") {
            var cache = LRUCache<String, Int>(limit: limit)
            var sum: UInt64 = 0
            for step in 0..<steps {
                let key = keys[(step &* 37) % keys.count]
                if step % 3 == 0 {
                    cache.set(step, for: key)
                } else if step % 3 == 1 {
                    sum &+= UInt64(cache.value(for: key) ?? 0)
                } else {
                    sum &+= UInt64(cache.peek(key) ?? 0)
                }
            }
            return sum &+ UInt64(cache.count)
        }
        #expect(report.digest > 0)
    }

    @Test func etagStoreValidateAndXattr() throws {
        let tags = (0..<1_000).map { $0 % 5 == 0 ? "W/\"etag-\($0)-bad\r\n\"" : "W/\"etag-\($0)-abcdef123456\"" }
        let validate = CoreBench.run("etagstore_validate_1k", samples: 25, batch: 5, unit: "1k_checks") {
            var valid = 0
            for tag in tags where ETagStore.isValid(tag) { valid += 1 }
            return UInt64(valid)
        }
        let dir = FileManager.default.temporaryDirectory.appending(path: "ytm-bench-etag-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "cached.json")
        try Data("{}".utf8).write(to: file)
        ETagStore.save("\"bench-etag-0001\"", for: file)
        let xattr = CoreBench.run("etagstore_xattr_load", samples: 25, batch: 50, unit: "load") {
            UInt64(ETagStore.load(for: file)?.count ?? 0)
        }
        #expect(validate.digest > 0 && xattr.digest > 0)
    }

    @Test func fileStoreSettingsLoad() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "ytm-bench-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = FileStore(directory: dir)
        store.save(Settings(), to: .settings)
        let report = CoreBench.run("filestore_settings_load", samples: 25, batch: 10, unit: "load") {
            let loaded = store.loadUnlessLocked(Settings.self, from: .settings, or: Settings())
            return UInt64(loaded?.quality.rawValue.count ?? 0)
        }
        #expect(report.digest > 0)
    }

    @Test func httpBody1MBStream() async throws {
        let payload = BenchFixtures.tiledPayload(bytes: 1 << 20)
        let url = try #require(URL(string: "https://music.youtube.com/bench-body"))
        let session = StubServer<CoreBenchmarks>.session
        let report = try await CoreBench.runAsync("http_body_1mb_stream", warmup: 1, samples: 7, batch: 1, unit: "MB") {
            Self.stub.reset([StubLog.Reply(status: 200, headers: ["Content-Length": "\(payload.count)"], body: payload)])
            let data = try await HTTP.body(of: URLRequest(url: url), session: session, limit: 2 << 20)
            return UInt64(data?.count ?? 0)
        }
        #expect(report.digest > 0)
    }

    @Test func authHeaderAndAllowlist() throws {
        let cookie = "PREF=tz=Europe.London; HSID=abc123; SSID=def456; APISID=ghi789; SAPISID=sapisid_value_123456; __Secure-1PAPISID=onep_value_123456; __Secure-3PAPISID=threep_value_123456; SIDCC=rot987654321"
        let origin = "https://music.youtube.com"
        let urls = try [
            "https://music.youtube.com/youtubei/v1/browse",
            "https://rr1---sn-4g5e6nze.googlevideo.com/videoplayback?itag=251",
            "https://lh3.googleusercontent.com/abc=w544-h544-l90-rj",
            "https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg",
            "https://lyrics.api.dacubeking.com/v2/lyrics",
            "https://evil.example.com/music.youtube.com",
        ].map { try #require(URL(string: $0)) }
        let auth = CoreBench.run("googleauth_authorization", samples: 25, batch: 100, unit: "sign") {
            UInt64(GoogleAuth.authorization(cookie: cookie, origin: origin, time: 1_765_000_000)?.count ?? 0)
        }
        let allow = CoreBench.run("hostallowlist_isallowed_600", samples: 25, batch: 10, unit: "600_urls") {
            var count = 0
            for _ in 0..<100 {
                for url in urls where HTTP.isAllowed(url) { count += 1 }
            }
            return UInt64(count)
        }
        #expect(auth.digest > 0 && allow.digest > 0)
    }

    @Test func csvAndM3U8RoundTrip1000() {
        let tracks = BenchFixtures.tracks(count: CoreBench.full ? 1_000 : 100)
        let csvReport = CoreBench.run("playlist_csv_roundtrip_1000", samples: 15, batch: 1, unit: "1k_rows") {
            let data = PlaylistExport.csv.data(of: tracks)
            let parsed = ImportRow.rows(in: data)
            return UInt64(parsed.rows.count &+ data.count)
        }
        let m3uReport = CoreBench.run("playlist_m3u8_roundtrip_1000", samples: 15, batch: 1, unit: "1k_rows") {
            let data = PlaylistExport.m3u8.data(of: tracks)
            let parsed = ImportRow.lines(in: data, m3u: true)
            return UInt64(parsed.rows.count &+ data.count)
        }
        #expect(csvReport.digest > 0 && m3uReport.digest > 0)
    }

    @Test func castMessageRoundTrip() {
        let message = CastMessage(
            destination: "transport-1234",
            namespace: CastMessage.Namespace.media,
            payload: #"{"type":"SEEK","requestId":42,"mediaSessionId":7,"currentTime":123.45}"#
        )
        let report = CoreBench.run("cast_message_roundtrip", samples: 25, batch: 200, unit: "frame") {
            let framed = message.framed
            let parsed = CastMessage(body: Array(framed)[4...])
            return UInt64(framed.count &+ (parsed?.payload.count ?? 0))
        }
        #expect(report.digest > 0)
    }

    @Test func audioFormatBestAndXtags() throws {
        let formats = try BenchFixtures.adaptiveFormats(count: 40)
        let report = CoreBench.run("audioformat_best_40", samples: 25, batch: 200, unit: "select") {
            let picked = bestAudio(formats, maxKbps: 256)
            return UInt64(picked?.itag ?? 0)
        }
        #expect(report.digest > 0)
    }

    @Test func lastFMSign50Batch() {
        let base = BenchFixtures.lastFMScrobbleParams(count: 50)
        let report = CoreBench.run("lastfm_sign_50_batch", samples: 25, batch: 20, unit: "batch50") {
            var params = base
            LastFMAPI.sign(&params, secret: "0123456789abcdef0123456789abcdef")
            return UInt64(params.last?.value.count ?? 0)
        }
        #expect(report.digest > 0)
    }

    @Test func solverRunnerWarmSolve() async throws {
        let script = BenchFixtures.largeSolverScript(paddingKB: CoreBench.full ? 250 : 8)
        let runner = Solver.Runner(idleTimeout: .seconds(60), timeLimit: .seconds(5))
        _ = try await runner.solve(script, n: "warm0", signature: "sig0")
        let report = try await CoreBench.runAsync("solver_runner_warm_solve", warmup: 2, samples: 15, batch: 5, unit: "solve") {
            let solved = try await runner.solve(script, n: "abc12345", signature: "sig98765")
            return UInt64((solved.n?.count ?? 0) &+ (solved.signature?.count ?? 0))
        }
        #expect(report.digest > 0)
    }
}
