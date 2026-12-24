import Foundation
@testable import YTMCore

/// Deterministic synthetic datasets for `CoreBenchmarks`
enum BenchFixtures {
    static func homeFeedJSON(shelves: Int, itemsPerShelf: Int) throws -> Data {
        var shelfObjects: [[String: Any]] = []
        for s in 0..<shelves {
            var items: [[String: Any]] = []
            for i in 0..<itemsPerShelf {
                let id = String(format: "vid%02d_%04dA", s, i)
                if s % 2 == 0 {
                    items.append(twoRowItem(id: id, title: "Track \(s)-\(i)", artist: "Artist \(i % 17)"))
                } else {
                    items.append(listItem(id: id, title: "Song \(s)-\(i)", artist: "Artist \(i % 23)", album: "Album \(i % 9)", index: i))
                }
            }
            let title = s == 0 ? "Speed dial" : "Shelf \(s)"
            shelfObjects.append([
                "musicCarouselShelfRenderer": [
                    "header": ["musicCarouselShelfBasicHeaderRenderer": ["title": ["runs": [["text": title]]]]],
                    "contents": items,
                ],
            ])
        }
        let root: [String: Any] = [
            "contents": [
                "singleColumnBrowseResultsRenderer": [
                    "tabs": [[
                        "tabRenderer": [
                            "content": [
                                "sectionListRenderer": [
                                    "contents": shelfObjects,
                                    "continuations": [["nextContinuationData": ["continuation": "BENCH_TOKEN_1"]]],
                                ],
                            ],
                        ],
                    ]],
                ],
            ],
        ]
        return try JSONSerialization.data(withJSONObject: root)
    }

    static func playlistTracksJSON(count: Int) throws -> Data {
        var items: [[String: Any]] = []
        items.reserveCapacity(count)
        for i in 0..<count {
            items.append(listItem(
                id: String(format: "plv_%07d", i),
                title: "Midnight Signal Part \(i)",
                artist: "Artist \(i % 40)",
                album: "LP Volume \(i % 25)",
                index: i
            ))
        }
        return try JSONSerialization.data(withJSONObject: ["items": items])
    }

    private static func twoRowItem(id: String, title: String, artist: String) -> [String: Any] {
        [
            "musicTwoRowItemRenderer": [
                "title": ["runs": [["text": title]]],
                "subtitle": [
                    "runs": [
                        ["text": "Song"],
                        ["text": " • "],
                        ["text": artist, "navigationEndpoint": ["browseEndpoint": ["browseId": "UC\(id)"]]],
                    ],
                ],
                "thumbnailRenderer": [
                    "musicThumbnailRenderer": [
                        "thumbnail": ["thumbnails": [["url": "https://lh3.googleusercontent.com/\(id)=w226-h226", "width": 226]]],
                    ],
                ],
                "navigationEndpoint": [
                    "watchEndpoint": [
                        "videoId": id,
                        "watchEndpointMusicSupportedConfigs": ["watchEndpointMusicConfig": ["musicVideoType": "MUSIC_VIDEO_TYPE_ATV"]],
                    ],
                ],
            ],
        ]
    }

    private static func listItem(id: String, title: String, artist: String, album: String, index: Int) -> [String: Any] {
        let mins = 2 + (index % 4)
        let secs = (index * 7) % 60
        return [
            "musicResponsiveListItemRenderer": [
                "playlistItemData": ["videoId": id],
                "overlay": [
                    "musicItemThumbnailOverlayRenderer": [
                        "content": [
                            "musicPlayButtonRenderer": [
                                "playNavigationEndpoint": [
                                    "watchEndpoint": [
                                        "videoId": id,
                                        "watchEndpointMusicSupportedConfigs": ["watchEndpointMusicConfig": ["musicVideoType": "MUSIC_VIDEO_TYPE_ATV"]],
                                    ],
                                ],
                            ],
                        ],
                    ],
                ],
                "thumbnail": [
                    "musicThumbnailRenderer": [
                        "thumbnail": ["thumbnails": [["url": "https://lh3.googleusercontent.com/\(id)=w120-h120", "width": 120]]],
                    ],
                ],
                "flexColumns": [
                    ["musicResponsiveListItemFlexColumnRenderer": ["text": ["runs": [["text": title]]]]],
                    [
                        "musicResponsiveListItemFlexColumnRenderer": [
                            "text": [
                                "runs": [
                                    ["text": artist, "navigationEndpoint": ["browseEndpoint": ["browseId": "UCa\(index % 40)"]]],
                                    ["text": " • "],
                                    ["text": album, "navigationEndpoint": ["browseEndpoint": [
                                        "browseId": "MPREb_\(index % 25)",
                                        "browseEndpointContextSupportedConfigs": ["browseEndpointContextMusicConfig": ["pageType": "MUSIC_PAGE_TYPE_ALBUM"]],
                                    ]]],
                                    ["text": " • "],
                                    ["text": String(format: "%d:%02d", mins, secs)],
                                ],
                            ],
                        ],
                    ],
                ],
            ],
        ]
    }

    static func enhancedLRC(lines: Int, wordsPerLine: Int) -> String {
        var out = "[offset:150]\n"
        out.reserveCapacity(lines * wordsPerLine * 18)
        for line in 0..<lines {
            let base = Double(line) * 2.5
            let mins = Int(base) / 60
            let secs = base - Double(mins * 60)
            out += String(format: "[%02d:%05.2f]", mins, secs)
            for word in 0..<wordsPerLine {
                let at = base + Double(word) * 0.22
                let wm = Int(at) / 60
                let ws = at - Double(wm * 60)
                out += String(format: "<%02d:%05.2f>word%d ", wm, ws, word)
            }
            out += "\n"
        }
        return out
    }

    static func captionsJSON3(events: Int) throws -> Data {
        var list: [[String: Any]] = []
        list.reserveCapacity(events)
        for i in 0..<events {
            list.append([
                "tStartMs": i * 1_800,
                "segs": [
                    ["utf8": "Line \(i) "],
                    ["utf8": "continues here"],
                ],
            ])
        }
        return try JSONSerialization.data(withJSONObject: ["events": list])
    }

    static func censoredLyricsPair(lines: Int) -> (censored: Lyrics, donors: [Lyrics]) {
        var censoredLines: [String] = []
        var cleanLines: [String] = []
        var starts: [Double] = []
        for i in 0..<lines {
            if i % 8 == 3 {
                censoredLines.append("Turn the s**t up loud tonight number \(i)")
                cleanLines.append("Turn the shit up loud tonight number \(i)")
            } else {
                let line = "Dancing under neon lights in verse \(i)"
                censoredLines.append(line)
                cleanLines.append(line)
            }
            starts.append(Double(i) * 2.5)
        }
        let censored = Lyrics(lines: censoredLines, starts: starts, source: "YouTube")
        let donor = Lyrics(lines: cleanLines, starts: starts, source: "LRCLIB")
        return (censored, [donor, donor])
    }

    static func replayDataset(full: Bool = CoreBench.full) throws -> (ReplayStats, ReplayDays) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        var stats = ReplayStats()
        let months = full ? 36 : 3
        let playsPerMonth = full ? 80 : 10
        let recentDays = full ? 90 : 7
        let playsPerDay = full ? 8 : 2
        let pool = tracks(count: full ? 320 : 40)
        var rng = CoreBench.RNG(seed: 0x1234_5678_9ABC_DEF0)
        // Populate 36 months and recent 90 daily buckets in full mode, smaller sample in smoke mode
        let start = Date(timeIntervalSince1970: 1_704_067_200)
        for monthOffset in 0..<months {
            guard let monthDate = calendar.date(byAdding: .month, value: monthOffset, to: start) else { continue }
            for i in 0..<playsPerMonth {
                let track = pool[rng.int(below: pool.count)]
                let dayDate = calendar.date(byAdding: .day, value: i % 27, to: monthDate) ?? monthDate
                stats.add(.init(track, plays: 1, seconds: Double(150 + (i % 120)), at: dayDate, calendar: calendar))
            }
        }
        let latest = calendar.date(byAdding: .day, value: 27, to: calendar.date(byAdding: .month, value: months - 1, to: start) ?? start) ?? start
        let from = calendar.date(byAdding: .day, value: -(recentDays - 1), to: latest) ?? latest
        let recentPool = min(120, pool.count)
        for offset in 0..<recentDays {
            let dayDate = calendar.date(byAdding: .day, value: offset, to: from) ?? from
            for _ in 0..<playsPerDay {
                let track = pool[rng.int(below: recentPool)]
                stats.add(.init(track, plays: 1, seconds: 195, at: dayDate, calendar: calendar))
            }
        }
        guard let range = ReplayDays(from: from, through: latest, calendar: calendar) else {
            throw YTMError(.parse, "Replay benchmark range failed")
        }
        return (stats, range)
    }

    static func tracks(count: Int) -> [Track] {
        var rng = CoreBench.RNG(seed: 0xCAFE_BABE_0001)
        var list: [Track] = []
        list.reserveCapacity(count)
        for i in 0..<count {
            let artistIndex = rng.int(below: 120)
            let albumIndex = rng.int(below: 300)
            let artist = artistIndex == 0 ? [] : [ArtistRef(id: "UC\(artistIndex)", name: "Artist \(artistIndex)")]
            let album = albumIndex == 0 ? nil : AlbumRef(id: "MPREb_\(albumIndex)", name: "Album \(albumIndex)")
            list.append(Track(
                id: String(format: "trk%08d", i),
                title: "Track \(i) Midnight Synth",
                artists: artist,
                album: album,
                duration: 140 + (i % 200),
                thumbnail: "https://lh3.googleusercontent.com/t\(i)=w120-h120",
                trackNumber: (i % 14) + 1
            ))
        }
        return list
    }

    static func mixedScriptSections(count: Int) -> [Section] {
        let flavours = [
            ("Midnight Synth", "Daft Punk", "Discovery"),
            ("Café Del Mar", "Beyoncé", "Renaissance"),
            ("東京ミッドナイト", "宇多田ヒカル", "First Love"),
            ("Земфира Ночь", "Земфира", "Прости меня моя любовь"),
        ]
        var list: [Track] = []
        list.reserveCapacity(count)
        for i in 0..<count {
            let pick = i % 10 < 7 ? flavours[0] : flavours[1 + (i % 3)]
            list.append(Track(
                id: String(format: "mix%08d", i),
                title: "\(pick.0) \(i)",
                artists: [ArtistRef(id: "UC\(i % 80)", name: pick.1)],
                album: AlbumRef(id: "MPREb_\(i % 60)", name: "\(pick.2) \(i % 60)")
            ))
        }
        return [.tracks(TrackSection(title: "Songs", tracks: list, mode: .section))]
    }

    static func blockedPolicy() -> Blocked {
        let artists = (0..<50).map { ArtistRef(id: "UC\($0 * 2)", name: "Artist \($0 * 2)") }
        let songs = Set((0..<50).map { String(format: "trk%08d", $0 * 19) })
        let listed = ListedArtists((0..<500).map { Substring("Listed Artist \($0)") })
        return Blocked(artists: artists, listed: listed, songs: songs)
    }

    static func adaptiveFormats(count: Int) throws -> [Format] {
        var list: [[String: Any]] = []
        list.reserveCapacity(count)
        for i in 0..<count {
            let opus = i % 2 == 0
            list.append([
                "itag": opus ? 251 - (i % 3) : 140 + (i % 2),
                "url": "https://rr1.googlevideo.com/videoplayback?itag=\(251 - (i % 3))&id=\(i)",
                "bitrate": 48_000 + (i * 8_000),
                "mimeType": opus ? "audio/webm; codecs=\"opus\"" : "audio/mp4; codecs=\"mp4a.40.2\"",
                "contentLength": "\(3_000_000 + i * 10_000)",
                "approxDurationMs": "210000",
                "audioChannels": 2,
                "isDrc": i % 7 == 0,
                "audioTrack": ["audioIsDefault": i % 3 == 0, "id": "en.\(i % 3)"],
                "xtags": i % 4 == 0 ? "acont=original:lang=en" : "acont=dubbed:lang=es",
            ])
        }
        let data = try JSONSerialization.data(withJSONObject: ["formats": list])
        return try JSON(data: data)["formats"].array.compactMap(Format.init(json:))
    }

    static func lastFMScrobbleParams(count: Int) -> LastFMAPI.Params {
        var params: LastFMAPI.Params = [("method", "track.scrobble"), ("api_key", "key123"), ("sk", "session456")]
        params.reserveCapacity(3 + count * 4)
        for i in 0..<count {
            params.append(("artist[\(i)]", "Artist \(i)"))
            params.append(("track[\(i)]", "Track Title \(i)"))
            params.append(("album[\(i)]", "Album Name \(i)"))
            params.append(("timestamp[\(i)]", "\(1_765_000_000 + i * 200)"))
        }
        return params
    }

    static func largeSolverScript(paddingKB: Int) -> String {
        let pad = String(repeating: "// benchmark padding line 0123456789abcdef\n", count: (paddingKB * 1024) / 43)
        return """
        \(pad)
        _result.n = function(s) { return s.split('').reverse().join(''); };
        _result.sig = function(s) { return s.toUpperCase(); };
        """
    }

    /// Byte `i` is `i &* 131` truncated, which repeats every 256 bytes, so one tile is repeated
    static func tiledPayload(bytes: Int) -> Data {
        let tile = (0..<256).map { UInt8(truncatingIfNeeded: $0 &* 131) }
        var data = Data(capacity: bytes)
        while data.count < bytes { data.append(contentsOf: tile.prefix(bytes - data.count)) }
        return data
    }
}
