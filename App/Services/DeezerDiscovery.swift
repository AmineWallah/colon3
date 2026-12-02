import Foundation

/// Similar songs and artists from Deezer's public API, for autoplay. No key or account, which
/// is the point: since December 2026 Last.fm only answers API keys of accounts with Pro.
///
/// Deezer has no "similar to this song", so similar songs are the seed artist's radio (their
/// songs mixed with similar artists'), and similar artists are its related artists. Neither has
/// a match score, so the order Deezer gives becomes one (first = 1, last near 0).
enum DeezerDiscovery {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 25
        return URLSession(configuration: configuration)
    }()

    /// Songs like this one: the radio of its artist (found through the song when Deezer has it,
    /// which gets the right artist for collaborations and common names).
    static func similarTracks(artist: String, title: String) async -> [LastFMSimilarTrack] {
        guard let id = await artistID(artist: artist, title: title) else { return [] }
        let tracks = await songs(at: "artist/\(id)/radio?limit=60")
        return ranked(tracks)
    }

    static func similarArtists(artist: String) async -> [LastFMSimilarArtist] {
        guard let id = await artistID(artist: artist, title: nil),
              let json = await json("artist/\(id)/related?limit=50") as? [String: Any],
              let data = json["data"] as? [[String: Any]] else { return [] }
        let names = data.compactMap { $0["name"] as? String }
        return names.enumerated().map { index, name in
            LastFMSimilarArtist(name: name, match: score(index, of: names.count))
        }
    }

    /// An artist's most popular songs on Deezer, most popular first.
    static func topTracks(artist: String) async -> [LastFMSimilarTrack] {
        guard let id = await artistID(artist: artist, title: nil) else { return [] }
        return await songs(at: "artist/\(id)/top?limit=15").map {
            LastFMSimilarTrack(title: $0.title, artist: $0.artist, match: 1)
        }
    }

    // MARK: Lookups

    /// Artist name (and song) → Deezer artist id. Remembered for the session.
    @MainActor private static var artistIDs: [String: Int] = [:]

    private static func artistID(artist: String, title: String?) async -> Int? {
        let key = TrackMatcher.normalizeName(artist)
        if let known = await MainActor.run(body: { artistIDs[key] }) { return known }
        var found: Int?
        // Through the song first: "artist:… track:…" picks the artist who actually recorded it.
        if let title {
            let query = "artist:\"\(quoted(artist))\" track:\"\(quoted(TrackMatcher.lookupTitle(title)))\""
            if let json = await json("search?limit=5&q=" + encoded(query)) as? [String: Any],
               let data = json["data"] as? [[String: Any]] {
                found = data.compactMap { entry -> Int? in
                    guard let credit = entry["artist"] as? [String: Any],
                          let name = credit["name"] as? String,
                          TrackMatcher.artistsOverlap(TrackMatcher.artistKeys(name), TrackMatcher.artistKeys(artist))
                    else { return nil }
                    return credit["id"] as? Int
                }.first
            }
        }
        if found == nil {
            // By name: the exact name if Deezer has it, else its first answer.
            let name = TrackMatcher.lookupArtist(artist)
            if let json = await json("search/artist?limit=5&q=" + encoded(name)) as? [String: Any],
               let data = json["data"] as? [[String: Any]] {
                let wanted = TrackMatcher.normalizeName(name)
                let exact = data.first { ($0["name"] as? String).map(TrackMatcher.normalizeName) == wanted }
                found = (exact ?? data.first)?["id"] as? Int
            }
        }
        if let found {
            let id = found
            await MainActor.run {
                if artistIDs.count > 500 { artistIDs.removeAll() }
                artistIDs[key] = id
            }
        }
        return found
    }

    private struct Song {
        let title: String
        let artist: String
    }

    private static func songs(at path: String) async -> [Song] {
        guard let json = await json(path) as? [String: Any],
              let data = json["data"] as? [[String: Any]] else { return [] }
        return data.compactMap { entry -> Song? in
            guard let title = entry["title"] as? String,
                  let artist = (entry["artist"] as? [String: Any])?["name"] as? String else { return nil }
            return Song(title: title, artist: artist)
        }
    }

    private static func ranked(_ songs: [Song]) -> [LastFMSimilarTrack] {
        songs.enumerated().map { index, song in
            LastFMSimilarTrack(title: song.title, artist: song.artist, match: score(index, of: songs.count))
        }
    }

    private static func score(_ index: Int, of count: Int) -> Double {
        guard count > 0 else { return 0 }
        return 1 - Double(index) / Double(count)
    }

    private static func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\"", with: "")
    }

    private static func encoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
    }

    /// nil on any failure, including Deezer's errors, which come back as 200 with an "error".
    private static func json(_ path: String) async -> Any? {
        guard let url = URL(string: "https://api.deezer.com/" + path) else { return nil }
        var request = URLRequest(url: url)
        request.setValue(HTTP.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let reply = try? await session.data(for: request),
              (reply.1 as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: reply.0) else { return nil }
        if let dictionary = object as? [String: Any], dictionary["error"] != nil {
            Diagnostics.shared.log("Deezer: \(path.prefix(60)) answered an error", category: "autoplay")
            return nil
        }
        return object
    }
}
