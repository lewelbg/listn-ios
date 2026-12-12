import SwiftUI
import Combine
import AVFoundation
import SafariServices
import WebKit
import UIKit

@main
struct ListnApp: App {
    var body: some Scene { WindowGroup { ContentView().preferredColorScheme(.dark) } }
}

struct Song: Codable, Identifiable {
    struct User: Codable { let name: String }
    let id: String
    let title: String
    let user: User
    let artwork: [String: String]?
    let isStreamable: Bool?
    let duration: Int?
    let streamURL: URL?
    let sourceURL: URL?
    var source: String { id.hasPrefix("jamendo:") ? "Jamendo" : "Audius" }
    var artistName: String { user.name }
    enum CodingKeys: String, CodingKey {
        case id, title, user, artwork, duration, streamURL, sourceURL
        case isStreamable = "is_streamable"
        case streamGated = "is_stream_gated"
        case available = "is_available"
        case streamConditions = "stream_conditions"
    }
    var coverURL: URL? {
        guard let value = artwork?["480x480"] ?? artwork?["150x150"] ?? artwork?["1000x1000"],
              let url = URL(string: value), url.scheme == "https" else { return nil }
        return url
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        guard !id.isEmpty, !title.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Titre ou identifiant vide"))
        }
        streamURL = try? c.decode(URL.self, forKey: .streamURL)
        sourceURL = try? c.decode(URL.self, forKey: .sourceURL)
        user = (try? c.decode(User.self, forKey: .user)) ?? User(name: "Artiste inconnu")
        artwork = (try? c.decode([String: String?].self, forKey: .artwork))?.compactMapValues { $0 }
        func flag(_ key: CodingKeys) -> Bool? {
            if let value = try? c.decode(Bool.self, forKey: key) { return value }
            if let value = try? c.decode(String.self, forKey: key) {
                switch value.lowercased() { case "true", "1": return true; case "false", "0": return false; default: return nil }
            }
            if let value = try? c.decode(Int.self, forKey: key), value == 0 || value == 1 { return value == 1 }
            return nil
        }
        // Never treat unknown availability as authorization to stream.
        isStreamable = flag(.isStreamable) == true && flag(.streamGated) != true && flag(.available) != false
        if let n = try? c.decode(Int.self, forKey: .duration) { duration = n }
        else if let n = try? c.decode(String.self, forKey: .duration) { duration = Int(n) }
        else { duration = nil }
    }
    init(jamendo t: JamendoTrack) {
        id = "jamendo:" + t.id; title = t.name; user = User(name: t.artist_name)
        artwork = t.image.map { ["480x480": $0] }; duration = t.duration
        streamURL = URL(string: t.audio); sourceURL = URL(string: t.shareurl ?? "https://www.jamendo.com/track/" + t.id)
        isStreamable = streamURL?.scheme == "https"
    }
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(user, forKey: .user)
        try c.encodeIfPresent(artwork, forKey: .artwork)
        try c.encodeIfPresent(isStreamable, forKey: .isStreamable)
        try c.encodeIfPresent(duration, forKey: .duration)
        try c.encodeIfPresent(streamURL, forKey: .streamURL)
        try c.encodeIfPresent(sourceURL, forKey: .sourceURL)
    }
}
struct TrackResponse: Decodable {
    let data: [Song]
    let skipped: Int
    private enum CodingKeys: String, CodingKey { case data }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        var list = try c.nestedUnkeyedContainer(forKey: .data)
        var songs: [Song] = []
        var rejected = 0
        while !list.isAtEnd {
            let item = try list.superDecoder()
            if let song = try? Song(from: item) { songs.append(song) }
            else { rejected += 1 }
        }
        data = songs
        skipped = rejected
    }
}

@MainActor
final class MusicStore: ObservableObject {
    @Published var authorized = true
    @Published var songs: [Song] = []
    @Published var current: Song?
    @Published var message = "Explore le catalogue gratuit d’Audius."
    @Published var busy = false
    @Published var hasMore = false
    @Published var activeQuery = ""
    private var nextOffset = 0
    private let pageSize = 50
    private var seenCatalogIDs = Set<String>()
    @Published var playing = false
    @Published var favorites: Set<String> = []
    private var saved: [Song] = []
    private var requestID = UUID()
    private let player = AVPlayer()
    private var observation: AnyCancellable?
    private var errorObservation: AnyCancellable?
    private var statusObservation: AnyCancellable?
    init() {
        if let data = UserDefaults.standard.data(forKey: "listn.audius.favorites"), let items = try? JSONDecoder().decode([Song].self, from: data) {
            saved = items; favorites = Set(items.map(\.id))
        }
        observation = player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
            Task { @MainActor in self?.playing = status == .playing }
        }
        errorObservation = NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime).receive(on: DispatchQueue.main).sink { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.message = "La piste est indisponible ou réservée."; self.playing = false
            }
        }
    }
    func connect() async { await search("") }
    func search(_ term: String) async {
        let token = UUID(); requestID = token
        activeQuery = term.trimmingCharacters(in: .whitespacesAndNewlines)
        songs = []; nextOffset = 0; seenCatalogIDs = []; hasMore = true; busy = false
        await fetchPage(token: token)
    }
    func loadMore() async {
        guard hasMore, !busy else { return }
        await fetchPage(token: requestID)
    }
    private func fetchPage(token: UUID) async {
        guard requestID == token, !busy, hasMore else { return }
        busy = true
        defer { if requestID == token { busy = false } }
        let query = activeQuery
        let offset = nextOffset
        var components = URLComponents(string: "https://api.audius.co/v1/tracks/" + (query.isEmpty ? "trending" : "search"))!
        components.queryItems = [URLQueryItem(name: "limit", value: String(pageSize)), URLQueryItem(name: "offset", value: String(offset)), URLQueryItem(name: "app_name", value: "listn-ios")]
        if !query.isEmpty { components.queryItems?.append(URLQueryItem(name: "query", value: query)) }
        guard let url = components.url else { return }
        do {
            let (data, response) = try await URLSession.shared.data(from: url)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            guard requestID == token else { return }
            guard (200...299).contains(http.statusCode) else {
                message = "Catalogue indisponible : Audius HTTP \(http.statusCode)."
                return
            }
            let result = try JSONDecoder().decode(TrackResponse.self, from: data)
            guard requestID == token else { return }
            let rawCount = result.data.count + result.skipped
            let fresh = result.data.filter { seenCatalogIDs.insert($0.id).inserted }
            songs.append(contentsOf: fresh.filter { $0.isStreamable == true })
            nextOffset += rawCount
            hasMore = rawCount >= pageSize && (!fresh.isEmpty || result.data.isEmpty) && (!query.isEmpty || nextOffset < 100)
            if songs.isEmpty && result.skipped > 0 {
                message = "Aucun titre compatible sur cette page · \(result.skipped) entrée(s) illisible(s)."
            } else {
                message = songs.isEmpty ? "Aucun titre accessible sur les pages chargées." : "\(songs.count) titres chargés · Audius"
            }
        } catch let error as DecodingError {
            guard requestID == token else { return }
            let context: DecodingError.Context
            switch error {
            case .dataCorrupted(let c), .typeMismatch(_, let c), .valueNotFound(_, let c), .keyNotFound(_, let c): context = c
            @unknown default: message = "Réponse Audius illisible."; return
            }
            let path = context.codingPath.map(\.stringValue).joined(separator: ".")
            message = "Réponse Audius illisible (\(path.isEmpty ? "racine JSON" : path))."
        } catch { if requestID == token { message = "Catalogue indisponible : \(error.localizedDescription)" } }
    }
    func play(_ song: Song) async {
        guard song.isStreamable == true else { message = "Ce titre n’est pas accessible en streaming."; return }
        let base = URL(string: "https://api.audius.co/v1/tracks")!.appendingPathComponent(song.id).appendingPathComponent("stream")
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "app_name", value: "listn-ios")]
        guard let url = (song.source == "Jamendo" ? song.streamURL : components.url), url.scheme == "https" else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item); current = song
            statusObservation = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] status in
                Task { @MainActor in if status == .failed { self?.message = "Lecture indisponible : piste réservée ou erreur réseau." } }
            }
            player.play(); message = "En cours : \(song.title) · \(song.source)"
        } catch { message = error.localizedDescription }
    }
    func pauseForExternal() { player.pause() }
    func togglePlayback() async {
        if player.timeControlStatus == .paused {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
                try AVAudioSession.sharedInstance().setActive(true)
                player.play()
            } catch { message = error.localizedDescription }
        } else { player.pause() }
    }
    func toggleFavorite(_ song: Song) {
        if favorites.contains(song.id) { saved.removeAll { $0.id == song.id } }
        else { saved.append(song) }
        favorites = Set(saved.map(\.id))
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "listn.audius.favorites") }
    }
    func favoriteSongs() async { requestID = UUID(); busy = false; hasMore = false; songs = saved; message = "\(saved.count) favoris" }
}


// Sources externes : pas de récupération de flux audio YouTube/SoundCloud.
struct RecordingResult: Decodable, Identifiable {
    struct Credit: Decodable { let name: String; let joinphrase: String? }
    let id: String; let title: String; let length: Int?; let disambiguation: String?
    let credits: [Credit]?
    enum CodingKeys: String, CodingKey { case id, title, length, disambiguation; case credits = "artist-credit" }
    var artist: String { credits?.map { $0.name + ($0.joinphrase ?? "") }.joined() ?? "Artiste inconnu" }
}
struct RecordingPage: Decodable { let count: Int; let recordings: [RecordingResult] }
struct RecordingLinks: Decodable {
    struct Relation: Decodable {
        struct Resource: Decodable { let resource: String }
        let url: Resource?
    }
    let relations: [Relation]?
}
struct JamendoTrack: Decodable, Identifiable {
    let id: String; let name: String; let artist_name: String; let audio: String
    let image: String?; let duration: Int?; let shareurl: String?; let license_ccurl: String?
}
struct JamendoPage: Decodable {
    struct Header: Decodable { let status: String; let error_message: String? }
    let headers: Header; let results: [JamendoTrack]
}
struct VideoResult: Decodable, Identifiable {
    struct VideoID: Decodable { let videoId: String? }
    struct Snippet: Decodable {
        struct Thumbnail: Decodable { let url: URL }
        let title: String; let channelTitle: String; let thumbnails: [String: Thumbnail]?
    }
    let video: VideoID; let snippet: Snippet
    enum CodingKeys: String, CodingKey { case video = "id"; case snippet }
    var id: String { video.videoId ?? "" }
}
struct VideoPage: Decodable { let items: [VideoResult]; let nextPageToken: String? }
// Only expose known Google error identifiers; never display keys or raw response bodies.
func youtubeFailure(_ status: Int, _ payload: Data) -> String {
    let root = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any]
    let error = root?["error"] as? [String: Any]
    let legacy = (error?["errors"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
    let details = (error?["details"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
    let reasons = Set(legacy + details)
    let explanation: String
    if !reasons.isDisjoint(with: ["API_KEY_INVALID", "keyInvalid", "API_KEY_EXPIRED", "keyExpired"]) {
        explanation = "Clé API invalide ou expirée. Vérifie la clé dans Sources musicales."
    } else if !reasons.isDisjoint(with: ["SERVICE_DISABLED", "accessNotConfigured", "apiNotActivated"]) {
        explanation = "YouTube Data API v3 non activée dans le projet de cette clé."
    } else if !reasons.isDisjoint(with: ["quotaExceeded", "dailyLimitExceeded", "rateLimitExceeded", "userRateLimitExceeded", "QUOTA_EXCEEDED", "RATE_LIMIT_EXCEEDED"]) || status == 429 {
        explanation = "Quota ou limite de requêtes atteint. Consulte les quotas Google Cloud."
    } else if !reasons.isDisjoint(with: ["API_KEY_SERVICE_BLOCKED", "API_KEY_HTTP_REFERRER_BLOCKED", "API_KEY_IP_ADDRESS_BLOCKED", "API_KEY_ANDROID_APP_BLOCKED", "API_KEY_IOS_APP_BLOCKED", "ipRefererBlocked", "refererBlocked"]) {
        explanation = "Restrictions de clé incompatibles. Vérifie les restrictions dans Google Cloud."
    } else if status == 403 || status == 401 {
        explanation = "Accès refusé. Vérifie l’activation, les restrictions et le quota de la clé."
    } else if status == 400 {
        explanation = "Requête refusée. Vérifie la clé et sa configuration."
    } else if (500...599).contains(status) {
        explanation = "Service YouTube temporairement indisponible."
    } else {
        explanation = "Réponse inattendue du service YouTube."
    }
    return "HTTP \(status) · \(explanation)"
}

func serviceURL(_ base: String, _ items: [String: String]) -> URL? {
    var c = URLComponents(string: base)
    c?.queryItems = items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    return c?.url
}
func youtubeSearch(_ term: String) -> URL? { serviceURL("https://www.youtube.com/results", ["search_query": term]) }
func soundcloudSearch(_ term: String) -> URL? { serviceURL("https://soundcloud.com/search/sounds", ["q": term]) }
func luceneText(_ term: String) -> String {
    let special = Set("+-&|!(){}[]^\"~*?:\\/")
    return term.map { special.contains($0) ? "\\" + String($0) : String($0) }.joined()
}
actor MusicBrainzThrottle {
    private var next = Date.distantPast
    func reserve() async throws {
        let start = max(Date(), next)
        next = start.addingTimeInterval(1.1)
        let delay = start.timeIntervalSinceNow
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        try Task.checkCancellation()
    }
}
@MainActor final class UniversalCatalog: ObservableObject {
    @Published var recordings: [RecordingResult] = []
    @Published var videos: [VideoResult] = []
    @Published var jamendo: [Song] = []
    @Published var messages: [String: String] = [:]
    @Published var loading = false
    @Published var query = ""
    @Published var moreRecordings = false
    @Published var moreJamendo = false
    @Published var moreVideos = false
    private var token = UUID()
    private var mbOffset = 0, jamOffset = 0
    private var videoToken: String?
    private let throttle = MusicBrainzThrottle()
    private let pageSize = 30
    func reset() { token = UUID(); loading = false; query = ""; recordings = []; videos = []; jamendo = []; messages = [:]; moreRecordings = false; moreJamendo = false; moreVideos = false }
    func search(_ term: String, youtubeKey: String, jamendoID: String) async {
        reset(); query = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        mbOffset = 0; jamOffset = 0; videoToken = nil
        moreRecordings = true; moreJamendo = !jamendoID.isEmpty; moreVideos = !youtubeKey.isEmpty
        await page(youtubeKey: youtubeKey, jamendoID: jamendoID)
    }
    func page(youtubeKey: String, jamendoID: String) async {
        guard !loading, !query.isEmpty else { return }
        let request = token, term = query
        loading = true
        defer { if token == request { loading = false } }
        async let mb: Void = loadRecordings(term, request)
        async let yt: Void = loadVideos(term, youtubeKey, request)
        async let jm: Void = loadJamendo(term, jamendoID, request)
        _ = await (mb, yt, jm)
    }
    private func data(_ url: URL, userAgent: String? = nil, headers: [String: String] = [:]) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let userAgent { req.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        for (key,value) in headers { req.setValue(value, forHTTPHeaderField: key) }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard (200...299).contains(http.statusCode) else {
            let description = url.host == "youtube.googleapis.com" ? youtubeFailure(http.statusCode, data) : "HTTP \(http.statusCode)"
            throw NSError(domain: "Catalogue", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: description])
        }
        return data
    }
    // Shares the same MusicBrainz rate limiter as catalogue search.
    func links(for recording: RecordingResult) async throws -> [URL] {
        try await throttle.reserve()
        guard let url = serviceURL("https://musicbrainz.org/ws/2/recording/" + recording.id, ["inc": "url-rels", "fmt": "json"]) else { throw URLError(.badURL) }
        let payload = try await data(url, userAgent: "ListnIOS/0.4.4 (https://github.com/lewelbg/listn-ios)")
        let result = try JSONDecoder().decode(RecordingLinks.self, from: payload)
        var seen = Set<URL>()
        return (result.relations ?? []).compactMap { $0.url.flatMap { URL(string: $0.resource) } }
            .filter { $0.scheme == "https" && (youtubeVideoID(from: $0) != nil || soundCloudTrackLink($0)) && seen.insert($0).inserted }
    }
    private func loadRecordings(_ term: String, _ request: UUID) async {
        guard token == request, moreRecordings else { return }
        let offset = mbOffset
        do {
            try await throttle.reserve(); guard token == request else { return }
            guard let url = serviceURL("https://musicbrainz.org/ws/2/recording/", ["query": luceneText(term), "fmt": "json", "limit": String(pageSize), "offset": String(offset)]) else { return }
            let payload = try await data(url, userAgent: "ListnIOS/0.4.4 (https://github.com/lewelbg/listn-ios)")
            let result = try JSONDecoder().decode(RecordingPage.self, from: payload)
            guard token == request else { return }
            var ids = Set(recordings.map(\.id)); recordings += result.recordings.filter { ids.insert($0.id).inserted }
            mbOffset += result.recordings.count; moreRecordings = !result.recordings.isEmpty && mbOffset < result.count
            messages["MusicBrainz"] = recordings.isEmpty ? "Aucun enregistrement trouvé." : "\(recordings.count) résultats affichés · références, pas de flux audio."
        } catch { if token == request { messages["MusicBrainz"] = "Recherche indisponible : \(error.localizedDescription)" } }
    }
    private func loadVideos(_ term: String, _ key: String, _ request: UUID) async {
        guard token == request, moreVideos, !key.isEmpty else { return }
        var params = ["part": "snippet", "q": term, "type": "video", "videoCategoryId": "10", "videoEmbeddable": "true", "videoSyndicated": "true", "maxResults": "25", "regionCode": "FR"]
        if let videoToken { params["pageToken"] = videoToken }
        guard let url = serviceURL("https://youtube.googleapis.com/youtube/v3/search", params) else { return }
        do {
            let payload = try await data(url, headers: ["X-Goog-Api-Key": key])
            let result = try JSONDecoder().decode(VideoPage.self, from: payload)
            guard token == request else { return }
            var ids = Set(videos.map(\.id)); videos += result.items.filter { !$0.id.isEmpty && ids.insert($0.id).inserted }
            videoToken = result.nextPageToken; moreVideos = videoToken != nil
            messages["YouTube"] = videos.isEmpty ? "Aucune vidéo musicale trouvée." : "\(videos.count) vidéos · lecteur YouTube intégré si autorisé."
        } catch {
            guard token == request else { return }
            if error is DecodingError {
                messages["YouTube"] = "Réponse reçue, mais format YouTube non reconnu."
            } else if (error as NSError).domain == "Catalogue" {
                messages["YouTube"] = error.localizedDescription
            } else {
                messages["YouTube"] = "Erreur de connexion YouTube (code \((error as NSError).code)). Vérifie Internet puis relance la recherche."
            }
        }
    }
    private func loadJamendo(_ term: String, _ key: String, _ request: UUID) async {
        guard token == request, moreJamendo, !key.isEmpty else { return }
        guard let url = serviceURL("https://api.jamendo.com/v3.0/tracks/", ["client_id": key, "format": "json", "search": term, "limit": String(pageSize), "offset": String(jamOffset), "audioformat": "mp32", "type": "single albumtrack", "include": "licenses"]) else { return }
        do {
            let payload = try await data(url)
            let result = try JSONDecoder().decode(JamendoPage.self, from: payload)
            guard token == request else { return }
            guard result.headers.status == "success" else { messages["Jamendo"] = result.headers.error_message ?? "Erreur API"; return }
            var ids = Set(jamendo.map(\.id)); jamendo += result.results.map { Song(jamendo: $0) }.filter { $0.isStreamable == true && ids.insert($0.id).inserted }
            jamOffset += result.results.count; moreJamendo = result.results.count == pageSize
            messages["Jamendo"] = jamendo.isEmpty ? "Aucun titre accessible." : "\(jamendo.count) titres affichés · streaming Jamendo."
        } catch { if token == request { messages["Jamendo"] = "Recherche indisponible : \(error.localizedDescription)" } }
    }
}


struct ProviderPage: Identifiable {
    enum Kind { case browser, youtube, soundcloud }
    let id = UUID()
    let title: String
    let url: URL
    let kind: Kind
    let fallback: URL?
}

struct OfficialBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.dismissButtonStyle = .close
        return controller
    }
    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}

struct OfficialEmbed: UIViewRepresentable {
    let page: ProviderPage
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.isOpaque = false
        view.backgroundColor = .black
        var request = URLRequest(url: page.url)
        if page.kind == .youtube, let appID = Bundle.main.bundleIdentifier {
            request.setValue("https://" + appID.lowercased(), forHTTPHeaderField: "Referer")
        }
        view.load(request)
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {}
    static func dismantleUIView(_ view: WKWebView, coordinator: ()) {
        view.stopLoading()
        view.loadHTMLString("", baseURL: nil)
    }
}

// Only standard public player links, never extract audio or bypass provider controls.
func youtubeVideoID(from url: URL) -> String? {
    guard url.scheme == "https", let host = url.host?.lowercased() else { return nil }
    let parts = url.pathComponents.filter { $0 != "/" }
    let id: String?
    if host == "youtu.be" { id = parts.first }
    else if ["youtube.com", "www.youtube.com", "m.youtube.com", "music.youtube.com"].contains(host) {
        if url.path == "/watch" { id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value }
        else if parts.count == 2 && ["shorts", "embed", "live"].contains(parts[0]) { id = parts[1] }
        else { id = nil }
    } else { id = nil }
    guard let id, id.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else { return nil }
    return id
}

func soundCloudTrackLink(_ url: URL) -> Bool {
    guard url.scheme == "https", let host = url.host?.lowercased(),
          ["soundcloud.com", "www.soundcloud.com", "m.soundcloud.com"].contains(host) else { return false }
    let parts = url.pathComponents.filter { $0 != "/" }
    return parts.count == 2 && !["discover", "search", "you", "stream", "charts", "pages", "upload"].contains(parts[0])
}

struct ContentView: View {
    @StateObject private var store = MusicStore()
    @State private var tab = 0
    @State private var term = ""
    @State private var expanded = false
    @StateObject private var universal = UniversalCatalog()
    @AppStorage("listn.youtube.apiKey") private var youtubeKey = ""
    @AppStorage("listn.jamendo.clientID") private var jamendoID = ""
    @State private var showSources = false
    @State private var providerPage: ProviderPage?
    @State private var browserPage: ProviderPage?
    @State private var linkedURLs: [URL] = []
    @State private var selectedRecording: RecordingResult?
    @State private var lookupBusy = false
    @State private var lookupMessage = ""
    @State private var lookupToken = UUID()
    @State private var providerLink = ""
    @State private var linkError = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    private func submitSearch() {
        lookupToken = UUID(); selectedRecording = nil; linkedURLs = []; lookupBusy = false
        let q = term.trimmingCharacters(in: .whitespacesAndNewlines)
        let yt = youtubeKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let jm = jamendoID.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { await store.search(q) }
        Task { await universal.search(q, youtubeKey: yt, jamendoID: jm) }
    }
    private func closeProvider() { providerPage = nil }
    private func playNative(_ song: Song) {
        closeProvider()
        Task { await store.play(song) }
    }
    private func openExternal(_ url: URL?) { guard let url else { return }; closeProvider(); store.pauseForExternal(); openURL(url) }
    private func openBrowser(_ url: URL?, title: String) {
        guard let url else { return }
        store.pauseForExternal()
        closeProvider()
        browserPage = ProviderPage(title: title, url: url, kind: .browser, fallback: nil)
    }
    private func openYouTube(_ id: String) {
        guard id.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil,
              let embed = serviceURL("https://www.youtube.com/embed/" + id, ["playsinline": "1", "autoplay": "0", "controls": "1"]) else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        store.pauseForExternal()
        providerPage = ProviderPage(title: "YouTube", url: embed, kind: .youtube, fallback: serviceURL("https://www.youtube.com/watch", ["v": id]))
    }
    private func openSoundCloud(_ url: URL) {
        guard soundCloudTrackLink(url), let embed = serviceURL("https://w.soundcloud.com/player/", ["url": url.absoluteString, "auto_play": "false", "show_artwork": "true", "visual": "true"]) else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        store.pauseForExternal()
        // Use the official widget unchanged; iOS and the provider decide whether playback continues.
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
        } catch { store.message = "Session audio : " + error.localizedDescription }
        providerPage = ProviderPage(title: "SoundCloud", url: embed, kind: .soundcloud, fallback: url)
    }
    private func findLinkedPlayers(_ recording: RecordingResult) {
        let token = UUID(); lookupToken = token
        selectedRecording = recording; linkedURLs = []; lookupMessage = ""; lookupBusy = true
        Task {
            do {
                let links = try await universal.links(for: recording)
                guard lookupToken == token else { return }
                linkedURLs = links
                lookupMessage = links.isEmpty ? "Aucun lien de lecture associé à cette fiche. Recherche une vidéo avec la clé YouTube gratuite ou utilise un lien compatible." : "Liens associés à cette fiche. Choisis un lecteur."
            } catch {
                guard lookupToken == token else { return }
                lookupMessage = "Liens indisponibles : " + error.localizedDescription
            }
            if lookupToken == token { lookupBusy = false }
        }
    }
    private func openProviderLink() {
        linkError = ""
        guard let url = URL(string: providerLink.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https", let host = url.host?.lowercased() else {
            linkError = "Colle un lien HTTPS YouTube ou SoundCloud."; return
        }
        if let id = youtubeVideoID(from: url) { openYouTube(id); return }
        if soundCloudTrackLink(url) {
            openSoundCloud(url)
        } else if ["on.soundcloud.com", "soundcloud.app.goo.gl"].contains(host) {
            openBrowser(url, title: "SoundCloud")
        } else { linkError = "Utilise un lien de morceau YouTube ou SoundCloud." }
    }
    // Kept outside ScrollView and its tab identity: switching tabs does not recreate the player.
    private func providerPanel(_ page: ProviderPage) -> some View {
        VStack(spacing: 5) {
            HStack {
                Label(page.title, systemImage: "play.rectangle").font(.caption.bold())
                Spacer()
                if let fallback = page.fallback {
                    Button { openBrowser(fallback, title: page.title) } label: { Image(systemName: "safari") }
                        .accessibilityLabel("Ouvrir la page officielle si la lecture est indisponible")
                }
                Button { closeProvider() } label: { Image(systemName: "xmark.circle.fill").font(.title2) }
                    .accessibilityLabel("Arrêter et fermer le lecteur")
            }.padding(.horizontal, 8)
            OfficialEmbed(page: page).id(page.id).frame(height: 220)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            Text(page.kind == .youtube ? "YouTube : lecture au premier plan uniquement." : "SoundCloud : arrière-plan selon le lecteur officiel et iOS.")
                .font(.caption2).foregroundStyle(.secondary)
        }.padding(8).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private let pink = Color(red: 1, green: 0.48, blue: 0.71)
    private let orange = Color(red: 1, green: 0.70, blue: 0.43)
    private let purple = Color(red: 0.61, green: 0.40, blue: 0.96)
    var background: some View {
        ZStack {
            Color(red: 0.07, green: 0.04, blue: 0.13)
            RadialGradient(colors: [pink.opacity(0.55), .clear], center: .topTrailing, startRadius: 0, endRadius: 340)
            RadialGradient(colors: [purple.opacity(0.35), .clear], center: .bottomLeading, startRadius: 0, endRadius: 350)
        }.ignoresSafeArea()
    }
    var body: some View {
        ZStack {
            background.allowsHitTesting(false)
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        HStack {
                            Text("listn.").font(.system(size: 48, weight: .black, design: .rounded)).tracking(-4)
                                .foregroundStyle(LinearGradient(colors: [orange, pink, purple], startPoint: .leading, endPoint: .trailing))
                            Spacer()
                            Button { showSources = true } label: { Image(systemName: "gearshape.fill").font(.title2).padding(10) }
                                .glassEffect(.regular.interactive(), in: .circle)
                                .accessibilityLabel("Configurer les sources musicales")
                        }
                        if tab == 0 { home }
                        if tab == 1 { searchView }
                        if tab == 2 { Text("Tes favoris.").font(.largeTitle.bold()); songList }
                        Text(store.message).font(.footnote).foregroundStyle(.secondary)
                    }.padding(20)
                }
                .id(tab)
                .scrollIndicators(.hidden)
                .scrollDismissesKeyboard(.interactively)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                // Separate layout region: the scroll view cannot sit under the controls.
                VStack(spacing: 8) {
                    if let page = providerPage { providerPanel(page) }
                    else if let song = store.current { miniPlayer(song) }
                    HStack(spacing: 4) {
                        tabButton(0, "house.fill", "Accueil")
                        tabButton(1, "magnifyingglass", "Recherche")
                        tabButton(2, "heart.fill", "Favoris")
                    }
                    .padding(5)
                    .background { Capsule().fill(.ultraThinMaterial).allowsHitTesting(false) }
                    .overlay { Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1).allowsHitTesting(false) }
                }
                .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 5)
                .background { Color(red: 0.10, green: 0.06, blue: 0.17).opacity(0.96).ignoresSafeArea(edges: .bottom).allowsHitTesting(false) }
                .layoutPriority(1)
            }
        }
        .sheet(isPresented: $expanded) { if let song = store.current { fullPlayer(song) } }
        .sheet(isPresented: $showSources) { sourceSettings }
        .sheet(item: $browserPage) { page in OfficialBrowser(url: page.url).ignoresSafeArea() }
        // YouTube requires a visible player. Do not retain it in the background.
        // Native audio and the official SoundCloud widget are not forcibly stopped here.
        .onChange(of: scenePhase) { _, phase in
            if phase == .background && providerPage?.kind == .youtube { closeProvider() }
        }
        .task { await store.search("") }
    }
    var home: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Good vibes.").font(.largeTitle.bold())
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 30).fill(LinearGradient(colors: [purple, pink, orange], startPoint: .topLeading, endPoint: .bottomTrailing))
                Circle().fill(orange.opacity(0.8)).frame(width: 125).blur(radius: 3).frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 18)
                VStack(alignment: .leading, spacing: 12) {
                    Text("FEEL EVERY SOUND.").font(.caption2.weight(.heavy)).tracking(3)
                    Text("Sunset\nsessions.").font(.system(size: 44, weight: .black)).tracking(-2)
                    Button { tab = 1; term = "sunset"; submitSearch() } label: {
                        Label("Explorer", systemImage: "play.fill").font(.headline).padding(12)
                    }.glassEffect(.regular.interactive(), in: .capsule)
                }.padding(22)
            }.frame(height: 245).clipShape(RoundedRectangle(cornerRadius: 30))
            Text("Ton mood.").font(.title2.bold())
            HStack {
                ForEach(["Chill", "Énergie", "Focus"], id: \.self) { mood in
                    Button(mood) { tab = 1; term = mood; submitSearch() }
                        .padding(12).frame(maxWidth: .infinity).glassEffect(.regular.interactive(), in: .capsule)
                }
            }
            Text("Tendances · Audius").font(.title2.bold())
            Text("Explore la sélection, ou recherche un titre ou un artiste dans le catalogue Audius.").font(.subheadline).foregroundStyle(.secondary)
            songList
        }
    }
    var searchView: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Découvrir.").font(.largeTitle.bold())
            Text("Recherche dans plusieurs catalogues. Les sources et modes de lecture sont indiqués.").font(.subheadline).foregroundStyle(.secondary)
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Artistes, titres…", text: $term).submitLabel(.search).onSubmit { submitSearch() }
                Button { submitSearch() } label: { Image(systemName: "arrow.right.circle.fill").font(.title2) }
            }.padding(16).glassEffect(.regular, in: .capsule)
            VStack(alignment: .leading, spacing: 8) {
                Text("Ouvrir un lien musical").font(.subheadline.weight(.semibold))
                HStack {
                    TextField("Lien YouTube ou SoundCloud", text: $providerLink).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().submitLabel(.go).onSubmit { openProviderLink() }
                    Button { openProviderLink() } label: { Image(systemName: "play.circle.fill").font(.title2) }.accessibilityLabel("Ouvrir le lecteur officiel")
                }.padding(12).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
                if !linkError.isEmpty { Text(linkError).font(.caption).foregroundStyle(.secondary) }
            }
            universalResults
            Text("Audius · lecture audio").font(.title2.bold())
            songList
        }
    }

    var universalResults: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !universal.query.isEmpty {
                Text("Lecture intégrée").font(.title2.bold())
                if youtubeKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button { showSources = true } label: {
                        Label("Activer la recherche YouTube gratuite", systemImage: "key.fill").frame(maxWidth: .infinity).padding(12)
                    }.glassEffect(.regular.interactive(), in: .capsule)
                    Text("Une clé API personnelle permet de trouver les vidéos directement ici, sans ouvrir de page de recherche.").font(.caption).foregroundStyle(.secondary)
                }
                Button { openBrowser(youtubeSearch(universal.query), title: "YouTube") } label: { Label("Recherche web YouTube (secours)", systemImage: "play.rectangle.fill").frame(maxWidth: .infinity).padding(12) }.glassEffect(.regular.interactive(), in: .capsule)
                Button { openBrowser(soundcloudSearch(universal.query), title: "SoundCloud") } label: { Label("Recherche web SoundCloud (secours)", systemImage: "waveform").frame(maxWidth: .infinity).padding(12) }.glassEffect(.regular.interactive(), in: .capsule)
                Text("La recherche s’ouvre dans une fenêtre intégrée à listn. Les vidéos compatibles utilisent le lecteur officiel visible. Certaines pistes peuvent être payantes, indisponibles ou accompagnées de publicités.").font(.caption).foregroundStyle(.secondary)
                if !youtubeKey.isEmpty {
                    Text("YouTube · vidéos").font(.title2.bold())
                    ForEach(universal.videos) { video in
                        Button { openYouTube(video.id) } label: {
                            HStack {
                                AsyncImage(url: video.snippet.thumbnails?["default"]?.url) { img in img.resizable().scaledToFill() } placeholder: { Color.purple.opacity(0.3) }.frame(width: 76, height: 48).clipShape(RoundedRectangle(cornerRadius: 8))
                                VStack(alignment: .leading) { Text(video.snippet.title).lineLimit(2); Text(video.snippet.channelTitle).font(.caption).foregroundStyle(.secondary) }
                                Spacer(); Image(systemName: "play.rectangle")
                            }.padding(8)
                        }.buttonStyle(.plain)
                    }
                    if let message = universal.messages["YouTube"] { Text(message).font(.caption).foregroundStyle(.secondary) }
                }
                Text("MusicBrainz · catalogue musical").font(.title2.bold())
                Text("Les fiches ne contiennent pas de flux audio. Recherche leurs liens associés pour ouvrir un lecteur intégré quand c’est possible.").font(.caption).foregroundStyle(.secondary)
                ForEach(universal.recordings) { recording in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: "music.note").frame(width: 36, height: 36).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
                            VStack(alignment: .leading) { Text(recording.title).font(.headline); Text(recording.artist).font(.caption).foregroundStyle(.secondary); if let d = recording.disambiguation, !d.isEmpty { Text(d).font(.caption2).foregroundStyle(.secondary) } }
                            Spacer()
                        }
                        HStack {
                            Button { findLinkedPlayers(recording) } label: { Label("Lecteurs intégrés", systemImage: "play.circle") }
                            if !youtubeKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("Vidéos") { term = recording.artist + " " + recording.title; submitSearch() }
                            }
                            Menu("Chercher") {
                                Button("YouTube") { openBrowser(youtubeSearch(recording.artist + " " + recording.title), title: "YouTube") }
                                Button("SoundCloud") { openBrowser(soundcloudSearch(recording.artist + " " + recording.title), title: "SoundCloud") }
                            }
                            Spacer()
                            Button { openExternal(URL(string: "https://musicbrainz.org/recording/" + recording.id)) } label: { Image(systemName: "info.circle") }.accessibilityLabel("Fiche MusicBrainz")
                        }.font(.caption).buttonStyle(.bordered)
                        if selectedRecording?.id == recording.id {
                            if lookupBusy { ProgressView() }
                            else {
                                Text(lookupMessage).font(.caption).foregroundStyle(.secondary)
                                ForEach(linkedURLs, id: \.self) { url in
                                    Button {
                                        if let id = youtubeVideoID(from: url) { openYouTube(id) }
                                        else { openSoundCloud(url) }
                                    } label: {
                                        Label(youtubeVideoID(from: url) != nil ? "Lire avec YouTube" : "Lire avec SoundCloud", systemImage: "play.fill")
                                    }.buttonStyle(.bordered)
                                }
                            }
                        }
                    }.padding(10).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                }
                if let message = universal.messages["MusicBrainz"] { Text(message).font(.caption).foregroundStyle(.secondary) }
                if !jamendoID.isEmpty {
                    Text("Jamendo · lecture audio").font(.title2.bold())
                    ForEach(universal.jamendo) { song in
                        HStack {
                            Button { playNative(song) } label: {
                                HStack { cover(song, size: 48); VStack(alignment: .leading) { Text(song.title).font(.headline); Text(song.artistName + " · Jamendo").font(.caption).foregroundStyle(.secondary) }; Spacer(); Image(systemName: "play.circle") }
                            }.buttonStyle(.plain)
                            Button { store.toggleFavorite(song) } label: { Image(systemName: store.favorites.contains(song.id) ? "heart.fill" : "heart") }.foregroundStyle(pink)
                            Button { openExternal(song.sourceURL) } label: { Image(systemName: "arrow.up.right.square") }.accessibilityLabel("Fiche et licence Jamendo")
                        }.padding(8)
                    }
                    if let message = universal.messages["Jamendo"] { Text(message).font(.caption).foregroundStyle(.secondary) }
                }
                if universal.loading { ProgressView().frame(maxWidth: .infinity) }
                else if universal.moreRecordings || universal.moreVideos || universal.moreJamendo {
                    Button { Task { await universal.page(youtubeKey: youtubeKey.trimmingCharacters(in: .whitespacesAndNewlines), jamendoID: jamendoID.trimmingCharacters(in: .whitespacesAndNewlines)) } } label: { Label("Autres résultats", systemImage: "arrow.down.circle").padding(12).frame(maxWidth: .infinity) }.glassEffect(.regular.interactive(), in: .capsule)
                }
            } else { Text("Entre un artiste ou un titre pour interroger les catalogues.").font(.caption).foregroundStyle(.secondary) }
        }
    }
    var sourceSettings: some View {
        NavigationStack {
            Form {
                Section("Sources disponibles sans compte") {
                    Text("Audius : lecture native des pistes autorisées.")
                    Text("MusicBrainz : références musicales et liens de recherche.")
                    Text("YouTube et SoundCloud : recherche dans une fenêtre intégrée et lecteurs officiels pour les liens compatibles.")
                }
                Section("YouTube · recherche intégrée facultative") {
                    SecureField("Clé API YouTube Data v3", text: $youtubeKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Link("Créer une clé API (quota gratuit)", destination: URL(string: "https://console.cloud.google.com/apis/library/youtube.googleapis.com")!)
                    Text("Active YouTube Data API v3 dans Google Cloud et crée une clé. Restreins-la à cette API. Ne publie jamais ta clé dans GitHub. Les résultats compatibles s’ouvrent dans le lecteur YouTube intégré.").font(.caption)
                }
                Section("Jamendo · lecture intégrée facultative") {
                    TextField("Client ID Jamendo", text: $jamendoID).textInputAutocapitalization(.never).autocorrectionDisabled()
                    Link("Inscription développeur Jamendo", destination: URL(string: "https://devportal.jamendo.com/")!)
                    Text("Usage personnel non commercial, selon les conditions de Jamendo. Les identifiants sont enregistrés localement, pas dans le dépôt.").font(.caption)
                }
                Section("Confidentialité") { Text("Les recherches sont envoyées aux services activés. Les identifiants sont stockés dans les préférences locales iOS, pas dans le trousseau sécurisé.").font(.caption) }
            }.navigationTitle("Sources musicales").toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { showSources = false; if tab == 1 { submitSearch() } } } }
        }
    }

    var songList: some View {
        LazyVStack(spacing: 12) {
            ForEach(store.songs, id: \.id) { song in
                HStack(spacing: 12) {
                    Button { playNative(song) } label: {
                        HStack(spacing: 12) {
                            cover(song, size: 52)
                            VStack(alignment: .leading) { Text(song.title).font(.headline).lineLimit(1); Text(song.artistName + " · " + song.source).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button { store.toggleFavorite(song); if tab == 2 { Task { await store.favoriteSongs() } } } label: { Image(systemName: store.favorites.contains(song.id) ? "heart.fill" : "heart").foregroundStyle(pink).padding(7) }
                }.padding(10).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
            }
            if tab != 2 {
                if store.busy { ProgressView().frame(maxWidth: .infinity).padding(12) }
                else if store.hasMore {
                    Button { Task { await store.loadMore() } } label: {
                        Label("Charger plus de titres", systemImage: "arrow.down.circle").font(.headline).padding(14).frame(maxWidth: .infinity)
                    }.glassEffect(.regular.interactive(), in: .capsule)
                } else if !store.songs.isEmpty {
                    Text(tab == 0 ? "Fin des tendances disponibles. Utilise Recherche pour explorer d’autres titres." : "Fin des résultats disponibles.").font(.footnote).foregroundStyle(.secondary).padding(8)
                }
            }
        }
    }
    @ViewBuilder func cover(_ song: Song, size: CGFloat) -> some View {
        if let url = song.coverURL { AsyncImage(url: url) { image in image.resizable().scaledToFill() } placeholder: { Rectangle().fill(purple.opacity(0.35)).overlay(ProgressView()) }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.17)) }
        else { RoundedRectangle(cornerRadius: size * 0.17).fill(LinearGradient(colors: [pink, purple], startPoint: .top, endPoint: .bottom)).frame(width: size, height: size).overlay(Image(systemName: "music.note")) }
    }
    func tabButton(_ index: Int, _ icon: String, _ label: String) -> some View {
        Button { tab = index; if index == 0 { universal.reset(); Task { await store.search("") } } else if index == 2 { universal.reset(); store.songs = []; Task { await store.favoriteSongs() } } else if index == 1 { store.songs = []; submitSearch() } } label: {
            VStack(spacing: 4) { Image(systemName: icon).font(.system(size: 19)); Text(label).font(.caption2.weight(.medium)) }.frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(tab == index ? pink : .white).background(tab == index ? .white.opacity(0.10) : .clear, in: Capsule())
                .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(tab == index ? .isSelected : [])
    }
    func miniPlayer(_ song: Song) -> some View {
        HStack(spacing: 10) {
            Button { expanded = true } label: { HStack { cover(song, size: 44); VStack(alignment: .leading) { Text(song.title).font(.headline).lineLimit(1); Text(song.artistName).font(.caption).foregroundStyle(.secondary) }; Spacer() } }.buttonStyle(.plain)
            Button { Task { await store.togglePlayback() } } label: { Image(systemName: store.playing ? "pause.fill" : "play.fill").font(.title2).padding(8) }.accessibilityLabel("Lecture ou pause")
        }.padding(12).glassEffect(.regular, in: .rect(cornerRadius: 25))
    }
    func fullPlayer(_ song: Song) -> some View {
        ZStack { background; VStack(spacing: 24) {
            Capsule().fill(.white.opacity(0.4)).frame(width: 36, height: 5).padding(.top)
            Text("EN COURS").font(.caption.weight(.bold)).tracking(3)
            GeometryReader { proxy in cover(song, size: min(proxy.size.width, proxy.size.height)).frame(maxWidth: .infinity, maxHeight: .infinity) }
            Text(song.title).font(.largeTitle.bold()).multilineTextAlignment(.center)
            Text(song.artistName).foregroundStyle(.secondary)
            HStack(spacing: 30) {
                Button { store.toggleFavorite(song) } label: { Image(systemName: store.favorites.contains(song.id) ? "heart.fill" : "heart").font(.title2).padding(16) }.glassEffect(.regular.interactive(), in: .circle)
                Button { Task { await store.togglePlayback() } } label: { Image(systemName: store.playing ? "pause.fill" : "play.fill").font(.largeTitle).padding(24) }.glassEffect(.regular.interactive(), in: .circle)
            }.padding(.bottom, 35)
        }.padding(24) }
    }
}
