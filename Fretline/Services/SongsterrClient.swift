import Foundation
import SwiftData
import Observation

// ⚠️ Songsterr no tiene API pública. Estos endpoints son los que usa su propio visor web
// y pueden cambiar sin aviso. Uso personal: descargar contenido de Songsterr va contra sus
// términos de uso. Todo lo específico de Songsterr está aislado en este archivo y en
// Web/songsterr/convert.js para poder quitarlo o arreglarlo fácilmente.

enum SongsterrError: LocalizedError {
    case invalidURL
    case http(Int, String)
    case badResponse(String)
    case conversion(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "That URL isn’t recognized. Paste a songsterr.com link (…-s12345) or the song number."
        case .http(429, _): return "Songsterr is getting too many requests right now. Wait a few seconds and try again."
        case .http(let code, let what): return "Songsterr returned \(code) when requesting \(what)."
        case .badResponse(let what): return "Unexpected response from Songsterr (\(what)). Their format may have changed."
        case .conversion(let msg): return "Couldn’t convert the tab: \(msg)"
        }
    }
}

struct SongsterrClient {
    struct Meta {
        let songId: Int
        let revisionId: Int
        let title: String
        let artist: String
        let image: String
        let partIds: [Int]
        let raw: [String: Any]
    }

    private static let cdnHosts = [
        "dqsljvtekg760.cloudfront.net",
        "d3d3l6a6rcgkaf.cloudfront.net",
        "d3rrfvx08uyjp1.cloudfront.net",
    ]

    /// Una sola sesión para toda la app: reutiliza la conexión y las cookies de Songsterr
    /// (antes se creaba una por petición, y cada búsqueda parecía un cliente nuevo).
    private static let sharedSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.httpAdditionalHeaders = [
            "Accept": "application/json",
            "Accept-Language": "en-US,en;q=0.9",
            "Referer": "https://www.songsterr.com/",
            "User-Agent": "Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
        ]
        return URLSession(configuration: config)
    }()

    var session: URLSession { Self.sharedSession }

    /// Resultados ya pedidos (búsqueda + página): volver a una búsqueda no repite la petición
    @MainActor private static var searchCache: [String: [SearchResult]] = [:]

    /// Acepta "https://www.songsterr.com/a/wsa/artista-cancion-tab-s12345", "…-s12345t2" o "12345".
    static func songId(from input: String) -> Int? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = Int(trimmed) { return id }
        guard let regex = try? NSRegularExpression(pattern: #"-s(\d+)(?:t\d+)?(?:[/?#]|$)"#) else { return nil }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, range: range),
              let r = Range(match.range(at: 1), in: trimmed) else { return nil }
        return Int(trimmed[r])
    }

    func fetchMeta(songId: Int) async throws -> Meta {
        let json = try await getJSON("https://www.songsterr.com/api/meta/\(songId)", what: "metadata")
        guard let dict = json as? [String: Any],
              let revisionId = (dict["revisionId"] as? NSNumber)?.intValue else {
            throw SongsterrError.badResponse("meta")
        }
        let tracks = dict["tracks"] as? [[String: Any]] ?? []
        let partIds = tracks.enumerated().map { i, t in (t["partId"] as? NSNumber)?.intValue ?? i }
        return Meta(songId: songId,
                    revisionId: revisionId,
                    title: dict["title"] as? String ?? "",
                    artist: dict["artist"] as? String ?? "",
                    image: dict["image"] as? String ?? "",
                    partIds: partIds.isEmpty ? [0] : partIds,
                    raw: dict)
    }

    func fetchPart(meta: Meta, partId: Int) async throws -> [String: Any] {
        var lastError: Error = SongsterrError.badResponse("track \(partId)")
        for host in Self.cdnHosts {
            do {
                let json = try await getJSON("https://\(host)/\(meta.songId)/\(meta.revisionId)/\(meta.image)/\(partId).json",
                                             what: "track \(partId)")
                if var dict = json as? [String: Any] {
                    // El nombre e instrumento suelen venir en meta.tracks
                    if let tracks = meta.raw["tracks"] as? [[String: Any]], partId < tracks.count {
                        let t = tracks[partId]
                        if dict["name"] == nil { dict["name"] = t["name"] ?? t["title"] ?? t["instrument"] }
                        if dict["instrumentId"] == nil { dict["instrumentId"] = t["instrumentId"] }
                        if dict["tuning"] == nil { dict["tuning"] = t["tuning"] }
                    }
                    return dict
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Todos los vídeos con puntos de sync. Ojo: en el JSON `feature` puede ser `null`,
    /// que llega como NSNull (no como nil), por eso se lee con `as? String`.
    func fetchVideos(meta: Meta) async -> [[String: Any]] {
        guard let json = try? await getJSON("https://www.songsterr.com/api/video-points/\(meta.songId)/\(meta.revisionId)/list",
                                            what: "videos"),
              let list = json as? [[String: Any]] else { return [] }
        return list.compactMap { item in
            guard let id = item["videoId"] as? String,
                  (item["status"] as? String) == "done",
                  let points = (item["points"] as? [NSNumber])?.map(\.doubleValue), !points.isEmpty else { return nil }
            var video: [String: Any] = ["videoId": id, "points": points]
            if let feature = item["feature"] as? String { video["feature"] = feature }
            return video
        }
    }

    struct SearchResult: Identifiable, Hashable {
        let songId: Int
        let title: String
        let artist: String
        let trackCount: Int
        var id: Int { songId }
    }

    /// Búsqueda de canciones (el mismo endpoint que usa el buscador de songsterr.com).
    /// `from` es el desplazamiento para paginar: from=20 devuelve los resultados 21–40.
    func search(_ pattern: String, from: Int = 0, size: Int = 20) async throws -> [SearchResult] {
        var components = URLComponents(string: "https://www.songsterr.com/api/songs")!
        components.queryItems = [URLQueryItem(name: "size", value: String(size)),
                                 URLQueryItem(name: "from", value: String(from)),
                                 URLQueryItem(name: "pattern", value: pattern)]
        guard let url = components.url?.absoluteString else { return [] }
        let cacheKey = "\(pattern.lowercased())|\(from)|\(size)"
        if let cached = await Self.searchCache[cacheKey] { return cached }
        let json = try await getJSON(url, what: "search results")
        guard let list = json as? [[String: Any]] else { throw SongsterrError.badResponse("search") }
        let results: [SearchResult] = list.compactMap { item in
            guard let id = (item["songId"] as? NSNumber)?.intValue else { return nil }
            return SearchResult(songId: id,
                                title: item["title"] as? String ?? "",
                                artist: item["artist"] as? String ?? "",
                                trackCount: (item["tracks"] as? [Any])?.count ?? 0)
        }
        await MainActor.run {
            if Self.searchCache.count > 200 { Self.searchCache.removeAll() }
            Self.searchCache[cacheKey] = results
        }
        return results
    }

    private func getJSON(_ urlString: String, what: String) async throws -> Any {
        guard let url = URL(string: urlString) else { throw SongsterrError.invalidURL }
        // La API de songsterr.com solo responde a navegadores: va por el WebView oculto.
        // Los JSON del CDN (cloudfront) siguen yendo por URLSession.
        if url.host == "www.songsterr.com" {
            return try await getJSONFromWeb(url, what: what)
        }
        let (data, response) = try await session.data(from: url)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw SongsterrError.http(http.statusCode, what)
        }
        return try JSONSerialization.jsonObject(with: data)
    }

    private func getJSONFromWeb(_ url: URL, what: String) async throws -> Any {
        var attempt = 0
        while true {
            let (status, body) = try await SongsterrWebFetcher.shared.fetch(url)
            // Limitado o bloqueado: recarga songsterr.com (cookies nuevas), espera y reintenta
            if (status == 429 || status == 403), attempt < 2 {
                attempt += 1
                await SongsterrWebFetcher.shared.reset()
                try await Task.sleep(for: .seconds(Double(attempt * 2)))
                continue
            }
            guard (200..<300).contains(status) else { throw SongsterrError.http(status, what) }
            guard let data = body.data(using: .utf8) else { throw SongsterrError.badResponse(what) }
            return try JSONSerialization.jsonObject(with: data)
        }
    }
}

/// Descarga una canción de Songsterr, la convierte a .gp (con alphaTab en un WebView oculto)
/// y la guarda en la biblioteca con su vídeo y puntos de sincronización.
@MainActor
@Observable
final class SongsterrImporter {
    private(set) var status: String?
    private(set) var isWorking = false
    @ObservationIgnored private lazy var engine = TabEngine()
    @ObservationIgnored private let client = SongsterrClient()

    func importSong(from input: String, into context: ModelContext) async throws -> Song {
        guard let songId = SongsterrClient.songId(from: input) else { throw SongsterrError.invalidURL }
        isWorking = true
        defer { isWorking = false; status = nil }

        status = "Looking up the song…"
        let meta = try await client.fetchMeta(songId: songId)

        var parts: [Any] = []
        for (n, partId) in meta.partIds.enumerated() {
            status = "Downloading track \(n + 1) of \(meta.partIds.count)…"
            parts.append(try await client.fetchPart(meta: meta, partId: partId))
        }

        status = "Looking for a synced video…"
        let videos = await client.fetchVideos(meta: meta)

        status = "Converting to Guitar Pro…"
        // El vídeo se elige en JS, donde se conoce el orden real de compases de la partitura
        let result = try await engine.convertSongsterr(meta: ["title": meta.title, "artist": meta.artist],
                                                       parts: parts,
                                                       videos: videos)

        let fileName = try SongLibrary.store(data: result.gpData, ext: "gp")
        let song = Song(title: meta.title.isEmpty ? result.title : meta.title,
                        artist: meta.artist.isEmpty ? result.artist : meta.artist,
                        fileName: fileName,
                        source: "songsterr",
                        songsterrId: songId,
                        youtubeVideoId: result.videoId,
                        syncPoints: result.syncPoints)
        context.insert(song)
        context.insert(ImportRecord(song: song))
        try? context.save()
        return song
    }
}
