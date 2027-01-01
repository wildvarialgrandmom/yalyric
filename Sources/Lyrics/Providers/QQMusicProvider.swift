import Foundation

/// QQ Music (QQ音乐) — two unauthenticated calls: song search → line-synced LRC.
///
/// Uses the endpoint that returns plain LRC, so no QRC decryption is needed.
public struct QQMusicProvider: LyricsProvider {
    public let source: LyricsSource = .qqmusic

    /// A track is often listed several times and only some copies carry lyrics.
    private static let maxCandidates = 2

    public init() {}

    public func fetch(track: TrackInfo) async throws -> Lyrics? {
        for query in queries(for: track) {
            for songMID in try await searchSongMIDs(query: query, track: track).prefix(Self.maxCandidates) {
                if let lyrics = try await fetchLyrics(songMID: songMID) { return lyrics }
            }
        }
        return nil
    }

    /// Title+artist first, then the bare title for romanised Spotify artists.
    private func queries(for track: TrackInfo) -> [String] {
        let title = track.searchTitles.last ?? track.name
        return track.artist.isEmpty ? [title] : ["\(title) \(track.artist)", title]
    }

    // MARK: - Step 1: song search → songmid

    private func searchSongMIDs(query: String, track: TrackInfo) async throws -> [String] {
        // Not `u.y.qq.com/cgi-bin/musicu.fcg`: its desktop search starts answering
        // code 2001 with no songs after a handful of requests.
        var components = URLComponents(string: "https://shc.y.qq.com/soso/fcgi-bin/search_for_qq_cp")!
        components.queryItems = [
            URLQueryItem(name: "w", value: query),
            URLQueryItem(name: "p", value: "1"),
            URLQueryItem(name: "n", value: "10"),
            URLQueryItem(name: "format", value: "json"),
        ]
        guard let url = components.url, let data = try await get(url),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let song = (json["data"] as? [String: Any])?["song"] as? [String: Any],
              let list = song["list"] as? [[String: Any]] else { return [] }

        return Self.rankedSongMIDs(from: list, track: track)
    }

    /// Acceptable search results, best first.
    ///
    /// QQ Music reports `interval` in **seconds**; `SearchMatchScore` expects milliseconds.
    static func rankedSongMIDs(from songs: [[String: Any]], track: TrackInfo) -> [String] {
        songs.compactMap { song -> (mid: String, score: Int, diff: Double)? in
            guard let mid = song["songmid"] as? String, !mid.isEmpty else { return nil }
            let seconds = (song["interval"] as? NSNumber)?.doubleValue
            let artist = (song["singer"] as? [[String: Any]])?
                .compactMap { $0["name"] as? String }
                .joined(separator: " ")
            let score = SearchMatchScore.score(
                provider: LyricsSource.qqmusic.rawValue,
                resultName: song["songname"] as? String,
                resultArtist: artist,
                resultDurationMs: seconds.map { $0 * 1000 },
                track: track
            )
            let diff = seconds.map { abs($0 - track.duration) } ?? .greatestFiniteMagnitude
            return (mid, score, diff)
        }
        .filter { $0.score >= SearchMatchScore.minimumScore }
        .sorted { $0.score != $1.score ? $0.score > $1.score : $0.diff < $1.diff }
        .map(\.mid)
    }

    // MARK: - Step 2: songmid → LRC

    private func fetchLyrics(songMID: String) async throws -> Lyrics? {
        var components = URLComponents(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")!
        components.queryItems = [
            URLQueryItem(name: "songmid", value: songMID),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "nobase64", value: "0"),
            URLQueryItem(name: "g_tk", value: "5381"),
        ]
        guard let url = components.url, let data = try await get(url) else { return nil }
        return Self.parseLyrics(from: data)
    }

    /// Decodes the base64 `lyric` field, and `trans` when a translation exists.
    /// Songs without lyrics answer with a non-zero `retcode` and no `lyric`.
    static func parseLyrics(from data: Data) -> Lyrics? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        func parse(_ key: String) -> [LyricLine] {
            guard let encoded = json[key] as? String,
                  let decoded = Data(base64Encoded: encoded),
                  let lrc = String(data: decoded, encoding: .utf8) else { return [] }
            return LRCParser.parse(lrc)
        }

        let original = parse("lyric")
        guard !original.isEmpty else { return nil }

        // QQ Music marks an untranslated line with "//".
        let translation = parse("trans").filter { $0.text != "//" }
        let lines = LyricAlignment.merge(original: original, translation: translation, romaji: [])
        return Lyrics(lines: lines, source: .qqmusic, isSynced: true)
    }

    private func get(_ url: URL) async throws -> Data? {
        var request = providerRequest(url: url, userAgent: "Mozilla/5.0")
        request.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
        let (data, response) = try await providerSession.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return data
    }
}
