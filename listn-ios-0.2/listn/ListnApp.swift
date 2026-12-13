import SwiftUI
import Combine
import AVFoundation
import UniformTypeIdentifiers
import MediaPlayer
import UIKit
import CryptoKit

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
    let album: String?
    let streamURL: URL?
    let sourceURL: URL?
    var source: String { id.hasPrefix("local:") ? "Import local" : id.hasPrefix("jamendo:") ? "Jamendo" : "Audius" }
    var artistName: String { user.name }
    enum CodingKeys: String, CodingKey {
        case id, title, user, artwork, duration, album, streamURL, sourceURL
        case isStreamable = "is_streamable"
        case streamGated = "is_stream_gated"
        case available = "is_available"
        case streamConditions = "stream_conditions"
        case purchaseable = "is_purchaseable"
    }
    var coverURL: URL? {
        for key in ["480x480", "1000x1000", "150x150", "640x640", "image"] {
            if let value = artwork?[key], let url = URL(string: value), url.scheme == "https", url.host != nil { return url }
        }
        return nil
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        guard !id.isEmpty, !title.isEmpty else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Titre ou identifiant vide"))
        }
        album = try? c.decode(String.self, forKey: .album)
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
        // Keep unknown status distinct from a denial. The official stream endpoint
        // enforces access; explicit restrictions are never retried or bypassed.
        if flag(.streamGated) == true || flag(.available) == false || flag(.isStreamable) == false || flag(.purchaseable) == true {
            isStreamable = false
        } else {
            isStreamable = flag(.isStreamable)
        }
        if let n = try? c.decode(Int.self, forKey: .duration) { duration = n }
        else if let n = try? c.decode(String.self, forKey: .duration) { duration = Int(n) }
        else { duration = nil }
    }
    init(localID: String, title: String, artist: String, duration: Int?, cover: String?, album: String? = nil) {
        id = "local:" + localID; self.title = title; user = User(name: artist)
        artwork = cover.map { ["480x480": $0] }; self.duration = duration; self.album = album
        streamURL = nil; sourceURL = nil; isStreamable = true
    }
    init(jamendo t: JamendoTrack) {
        id = "jamendo:" + t.id; title = t.name; user = User(name: t.artist_name)
        artwork = t.image.map { ["480x480": $0] }; duration = t.duration; album = nil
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
        try c.encodeIfPresent(album, forKey: .album)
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
    @Published var elapsed: Double = 0
    @Published var total: Double = 0
    @Published var loadingAudio = false
    @Published var playbackError: String? = nil
    @Published var localSongs: [Song] = []
    @Published var importMessage = ""
    private var timeObserver: Any?
    private var endObservation: AnyCancellable?
    @Published private(set) var playQueue: [Song] = []
    @Published private(set) var queueIndex = 0
    @Published private(set) var shuffleEnabled = false
    @Published private(set) var repeatMode = 0 // 0 off, 1 all, 2 one
    @Published private(set) var importingAudio = false
    private var originalQueue: [Song] = []
    var canNext: Bool { queueIndex + 1 < playQueue.count || (repeatMode == 1 && !playQueue.isEmpty) }
    func toggleShuffle() {
        shuffleEnabled.toggle()
        guard let song = current, !playQueue.isEmpty else { return }
        if shuffleEnabled {
            originalQueue = playQueue
            playQueue = [song] + playQueue.filter { $0.id != song.id }.shuffled()
            queueIndex = 0
        } else {
            playQueue = originalQueue
            if let index = playQueue.firstIndex(where: { $0.id == song.id }) { queueIndex = index }
            else { playQueue.insert(song, at: 0); queueIndex = 0 }
        }
        updateNowPlaying()
    }
    func cycleRepeat() { repeatMode = (repeatMode + 1) % 3; updateNowPlaying() }
    func chooseQueueItem(_ index: Int) async {
        guard playQueue.indices.contains(index) else { return }
        await play(playQueue[index])
    }
    private var nowPlayingToken = UUID()
    private var artworkTask: Task<Void, Never>?
    private let remote = MPRemoteCommandCenter.shared()
    private var remoteTargets: [(MPRemoteCommand, Any)] = []
    @Published var favorites: Set<String> = []
    @Published private(set) var saved: [Song] = []
    private var requestID = UUID()
    private let player = AVPlayer()
    private var observation: AnyCancellable?
    private var errorObservation: AnyCancellable?
    private var statusObservation: AnyCancellable?
    init() {
        if let data = UserDefaults.standard.data(forKey: "listn.audius.favorites"), let items = try? JSONDecoder().decode([Song].self, from: data) {
            saved = items; favorites = Set(items.map(\.id))
        }
        if let data = UserDefaults.standard.data(forKey: "listn.local.songs"), let items = try? JSONDecoder().decode([Song].self, from: data) { localSongs = items }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.elapsed = time.seconds.isFinite ? max(0, time.seconds) : 0
                let duration = self.player.currentItem?.duration.seconds ?? 0
                if duration.isFinite && duration > 0 && abs(self.total - duration) > 0.5 { self.total = duration; self.updateNowPlaying() }
            }
        }
        endObservation = NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime).receive(on: DispatchQueue.main).sink { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                if self.repeatMode == 2, let song = self.current { await self.play(song) }
                else if self.canNext { await self.next() }
                else { self.player.pause(); self.seek(0) }
            }
        }
        remoteTargets = [
            (remote.playCommand, remote.playCommand.addTarget { [weak self] _ in Task { @MainActor in self?.resume() }; return .success }),
            (remote.pauseCommand, remote.pauseCommand.addTarget { [weak self] _ in Task { @MainActor in self?.player.pause() }; return .success }),
            (remote.nextTrackCommand, remote.nextTrackCommand.addTarget { [weak self] _ in Task { @MainActor in await self?.next() }; return .success }),
            (remote.previousTrackCommand, remote.previousTrackCommand.addTarget { [weak self] _ in Task { @MainActor in await self?.previous() }; return .success }),
            (remote.changePlaybackPositionCommand, remote.changePlaybackPositionCommand.addTarget { [weak self] event in
                guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
                let position = event.positionTime
                Task { @MainActor in self?.seek(position) }; return .success
            })
        ]
        observation = player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main).sink { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
                self.playing = status == .playing
                self.loadingAudio = status == .waitingToPlayAtSpecifiedRate
                self.updateNowPlaying()
            }
        }
        errorObservation = NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime).receive(on: DispatchQueue.main).sink { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.playbackError = "La piste est indisponible ou réservée."; self.playing = false; self.loadingAudio = false
            }
        }
    }
    func connect() async { await search("") }
    func search(_ term: String) async {
        guard !Task.isCancelled else { return }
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
        if !query.isEmpty { components.queryItems?.append(URLQueryItem(name: "query", value: query)); components.queryItems?.append(URLQueryItem(name: "includePurchaseable", value: "false")) }
        guard let url = components.url else { return }
        do {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 20))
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
            songs.append(contentsOf: fresh.filter { $0.isStreamable != false })
            nextOffset += rawCount
            hasMore = rawCount >= pageSize && (!fresh.isEmpty || result.data.isEmpty) && (!query.isEmpty || nextOffset < 100)
            if songs.isEmpty && result.skipped > 0 {
                message = "Aucun titre compatible sur cette page · \(result.skipped) entrée(s) illisible(s)."
            } else {
                let restricted = result.data.filter { $0.isStreamable == false }.count
                message = songs.isEmpty ? "Audius : \(rawCount) reçus, \(restricted) non accessibles, \(result.skipped) illisibles." : "\(songs.count) titres affichés · Audius"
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
    private func localDirectory() throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("ListnAudio", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    func localURL(_ song: Song) -> URL? {
        guard song.source == "Import local", let directory = try? localDirectory() else { return nil }
        let name = String(song.id.dropFirst("local:".count))
        guard !name.contains("/"), !name.contains("..") else { return nil }
        let url = directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }
    func localCover(_ song: Song) -> UIImage? {
        guard let url = localURL(song) else { return nil }
        return UIImage(contentsOfFile: url.appendingPathExtension("jpg").path)
    }
    nonisolated private static func digest(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hash = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty { hash.update(data: chunk) }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        } catch { return nil }
    }
    func importAudio(_ urls: [URL]) async {
        guard !importingAudio else { return }
        importingAudio = true
        defer { importingAudio = false }
        importMessage = "Analyse des fichiers…"
        let extensions: Set<String> = ["mp3", "m4a", "aac", "wav", "aiff", "aif", "flac", "caf"]
        var imported = 0, duplicates = 0, failed = 0
        var hashes = Set<String>()
        let existing = localSongs.compactMap { localURL($0) }
        hashes = await Task.detached(priority: .utility) { Set(existing.compactMap { Self.digest($0) }) }.value
        for root in urls {
            let granted = root.startAccessingSecurityScopedResource()
            defer { if granted { root.stopAccessingSecurityScopedResource() } }
            var candidates: [URL] = []
            if (try? root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
                    for case let file as URL in enumerator {
                        if let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), values.isRegularFile == true, values.isSymbolicLink != true, extensions.contains(file.pathExtension.lowercased()) { candidates.append(file) }
                    }
                } else { failed += 1 }
            } else if extensions.contains(root.pathExtension.lowercased()) { candidates = [root] }
            for url in candidates {
                if Task.isCancelled { break }
                let hash = await Task.detached(priority: .utility) { Self.digest(url) }.value
                if let hash, hashes.contains(hash) { duplicates += 1; continue }
                var copied: URL?
                do {
                    let name = UUID().uuidString + "." + url.pathExtension.lowercased()
                    let target = try localDirectory().appendingPathComponent(name)
                    try FileManager.default.copyItem(at: url, to: target)
                    copied = target
                    let asset = AVURLAsset(url: target)
                    guard (try? await asset.load(.isPlayable)) == true else { try? FileManager.default.removeItem(at: target); failed += 1; continue }
                    let metadata = (try? await asset.load(.commonMetadata)) ?? []
                    let titleItem = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierTitle).first
                    let artistItem = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtist).first
                    let albumItem = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierAlbumName).first
                    let artworkItem = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).first
                    let title: String? = try? await titleItem?.load(.stringValue)
                    let artist: String? = try? await artistItem?.load(.stringValue)
                    let album: String? = try? await albumItem?.load(.stringValue)
                    let length = (try? await asset.load(.duration))?.seconds
                    if let raw = try? await artworkItem?.load(.dataValue), let image = UIImage(data: raw), let jpg = image.jpegData(compressionQuality: 0.85) { try? jpg.write(to: target.appendingPathExtension("jpg"), options: .atomic) }
                    let duration = length.flatMap { $0.isFinite && $0 >= 0 && $0 < Double(Int.max) ? Int($0) : nil }
                    localSongs.append(Song(localID: name, title: title ?? url.deletingPathExtension().lastPathComponent, artist: artist ?? "Artiste inconnu", duration: duration, cover: nil, album: album))
                    if let hash { hashes.insert(hash) }
                    imported += 1
                    if let data = try? JSONEncoder().encode(localSongs) { UserDefaults.standard.set(data, forKey: "listn.local.songs") }
                    importMessage = "Import : \(imported) ajoutés · \(duplicates) doublons"
                } catch { if let copied { try? FileManager.default.removeItem(at: copied) }; failed += 1 }
            }
        }
        importMessage = "\(imported) ajoutés · \(duplicates) doublons · \(failed) erreurs."
    }
    func play(_ song: Song, queue: [Song]? = nil) async {
        guard song.isStreamable != false else { playbackError = "Ce titre n’est pas accessible en streaming."; return }
        // Change the queue only once a playable source has been validated below.
        let url: URL?
        if song.source == "Import local" { url = localURL(song) }
        else if song.source == "Jamendo" { url = song.streamURL }
        else {
            let base = URL(string: "https://api.audius.co/v1/tracks")!.appendingPathComponent(song.id).appendingPathComponent("stream")
            var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
            components?.queryItems = [URLQueryItem(name: "app_name", value: "listn-ios")]
            url = components?.url
        }
        guard let url, url.isFileURL || url.scheme == "https" else { playbackError = "Adresse audio manquante ou fichier introuvable."; return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            if let queue {
                originalQueue = queue.contains(where: { $0.id == song.id }) ? queue : [song] + queue
                playQueue = shuffleEnabled ? [song] + originalQueue.filter { $0.id != song.id }.shuffled() : originalQueue
            } else if !playQueue.contains(where: { $0.id == song.id }) { playQueue = [song]; originalQueue = playQueue }
            queueIndex = playQueue.firstIndex { $0.id == song.id } ?? 0
            playbackError = nil; elapsed = 0; total = Double(max(0, song.duration ?? 0)); loadingAudio = true
            let item = AVPlayerItem(url: url)
            current = song; nowPlayingToken = UUID(); artworkTask?.cancel()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            player.replaceCurrentItem(with: item)
            statusObservation = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self, weak item] status in
                Task { @MainActor in
                    guard let self, let item, item === self.player.currentItem else { return }
                    if status == .failed { self.playbackError = "Lecture indisponible : " + (item.error?.localizedDescription ?? "erreur du flux audio"); self.loadingAudio = false; self.playing = false }
                    if status == .readyToPlay { self.loadingAudio = false }
                }
            }
            player.play(); updateNowPlaying(); loadNowPlayingArtwork(song)
        } catch { playbackError = error.localizedDescription; loadingAudio = false }
    }
    func resume() {
        guard current != nil else { return }
        do { try AVAudioSession.sharedInstance().setCategory(.playback); try AVAudioSession.sharedInstance().setActive(true); player.play() }
        catch { playbackError = error.localizedDescription }
    }
    func togglePlayback() async {
        if player.timeControlStatus == .paused { if player.currentItem?.status == .failed, let song = current { await play(song) } else { resume() } } else { player.pause() }
    }
    func next() async {
        guard canNext else { return }
        await chooseQueueItem(queueIndex + 1 < playQueue.count ? queueIndex + 1 : 0)
    }
    func previous() async { if elapsed > 3 || queueIndex == 0 { seek(0) } else { await chooseQueueItem(queueIndex - 1) } }
    func seek(_ seconds: Double) { guard seconds.isFinite, total > 0 else { return }; player.seek(to: CMTime(seconds: min(max(0, seconds), total), preferredTimescale: 600)); elapsed = min(max(0, seconds), total); updateNowPlaying() }
    private func updateNowPlaying() {
        guard let song = current else { return }
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyTitle] = song.title; info[MPMediaItemPropertyArtist] = song.artistName
        if total > 0 { info[MPMediaItemPropertyPlaybackDuration] = total }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        remote.nextTrackCommand.isEnabled = canNext
        remote.previousTrackCommand.isEnabled = current != nil
    }
    private func loadNowPlayingArtwork(_ song: Song) {
        let token = nowPlayingToken
        if let image = localCover(song) { setNowPlayingArtwork(image); return }
        guard let url = song.coverURL else { return }
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url), !Task.isCancelled, let image = UIImage(data: data), let self, self.nowPlayingToken == token else { return }
            self.setNowPlayingArtwork(image)
        }
    }
    private func setNowPlayingArtwork(_ image: UIImage) {
        var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
        info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
    func toggleFavorite(_ song: Song) {
        if favorites.contains(song.id) { saved.removeAll { $0.id == song.id } }
        else { saved.append(song) }
        favorites = Set(saved.map(\.id))
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "listn.audius.favorites") }
    }
    func stopCatalogRequests() { requestID = UUID(); busy = false; hasMore = false }
}


struct JamendoTrack: Decodable, Identifiable {
    let id: String; let name: String; let artist_name: String; let audio: String
    let image: String?; let duration: Int?; let shareurl: String?; let license_ccurl: String?
}
struct JamendoPage: Decodable {
    struct Header: Decodable { let status: String; let error_message: String? }
    let headers: Header; let results: [JamendoTrack]
}
func serviceURL(_ base: String, _ items: [String: String]) -> URL? {
    var c = URLComponents(string: base)
    c?.queryItems = items.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
    return c?.url
}
@MainActor final class JamendoCatalog: ObservableObject {
    @Published var songs: [Song] = []
    @Published var message = ""
    @Published var loading = false
    @Published var hasMore = false
    private var token = UUID()
    private var offset = 0
    private var term = ""
    private var key = ""
    func reset() { token = UUID(); loading = false; songs = []; message = ""; hasMore = false }
    func search(_ term: String, key: String) async {
        guard !Task.isCancelled else { return }
        reset(); self.term = term; self.key = key; offset = 0; hasMore = !key.isEmpty
        if hasMore { await loadMore() }
    }
    func loadMore() async {
        guard hasMore, !loading else { return }
        let request = token; loading = true
        defer { if token == request { loading = false } }
        var params = ["client_id": key, "format": "json", "limit": "30", "offset": String(offset), "audioformat": "mp32", "order": "popularity_total"]
        if !term.isEmpty { params["search"] = term; params["order"] = "relevance" }
        guard let url = serviceURL("https://api.jamendo.com/v3.0/tracks/", params) else { return }
        do {
            let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 20))
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { throw URLError(.badServerResponse) }
            let page = try JSONDecoder().decode(JamendoPage.self, from: data)
            guard token == request else { return }
            guard page.headers.status == "success" else { message = page.headers.error_message ?? "Erreur Jamendo"; return }
            var ids = Set(songs.map(\.id)); songs += page.results.map { Song(jamendo: $0) }.filter { $0.isStreamable == true && ids.insert($0.id).inserted }
            offset += page.results.count; hasMore = page.results.count == 30
            message = songs.isEmpty ? "Aucun titre trouvé." : "\(songs.count) titres affichés"
        } catch { if token == request { message = "Jamendo : " + error.localizedDescription } }
    }
}

struct ContentView: View {
    @StateObject private var store = MusicStore()
    @StateObject private var jamendo = JamendoCatalog()
    @AppStorage("listn.jamendo.clientID") private var jamendoID = ""
    @State private var tab = 0
    @State private var term = ""
    @State private var expanded = false
    @State private var showSettings = false
    @State private var importing = false
    @State private var showQueue = false
    @State private var groupByAlbum = false
    @State private var searchTask: Task<Void, Never>?
    private let appVersion = "0.7.0"
    private let pink = Color(red: 1, green: 0.48, blue: 0.71)
    private let orange = Color(red: 1, green: 0.70, blue: 0.43)
    private let purple = Color(red: 0.61, green: 0.40, blue: 0.96)
    private var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? appVersion }
    var background: some View {
        ZStack {
            Color(red: 0.07, green: 0.04, blue: 0.13)
            RadialGradient(colors: [pink.opacity(0.55), .clear], center: .topTrailing, startRadius: 0, endRadius: 340)
            RadialGradient(colors: [purple.opacity(0.35), .clear], center: .bottomLeading, startRadius: 0, endRadius: 350)
        }.ignoresSafeArea().allowsHitTesting(false)
    }
    private func load(_ query: String) {
        searchTask?.cancel()
        let key = jamendoID.trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask = Task {
            async let audio: Void = store.search(query)
            async let jam: Void = jamendo.search(query, key: key)
            _ = await (audio, jam)
        }
    }
    private func switchTab(_ index: Int) {
        guard tab != index else { return }
        tab = index
        if index == 0 { load("") }
        else if index == 1 { load(term) }
        else { searchTask?.cancel(); jamendo.reset(); store.stopCatalogRequests() }
    }
    private var localMatches: [Song] {
        let q = term.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty ? store.localSongs : store.localSongs.filter { ($0.title + " " + $0.artistName + " " + ($0.album ?? "")).localizedCaseInsensitiveContains(q) }
    }
    var body: some View {
        ZStack {
            background
            VStack(spacing: 0) {
                HStack {
                    Text("listn.").font(.system(size: 42, weight: .black, design: .rounded)).tracking(-3)
                        .foregroundStyle(LinearGradient(colors: [orange, pink, purple], startPoint: .leading, endPoint: .trailing))
                    Text("v" + version).font(.caption.monospaced()).padding(6).background(.white.opacity(0.12), in: Capsule())
                    Spacer()
                    Button { showSettings = true } label: { Image(systemName: "gearshape.fill").font(.title2).padding(10) }
                        .glassEffect(.regular.interactive(), in: .circle).accessibilityLabel("Réglages")
                }.padding(.horizontal, 20).padding(.vertical, 6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if tab == 0 { home }
                        else if tab == 1 { searchView }
                        else { library }
                    }.padding(20)
                }.id(tab).scrollIndicators(.hidden).scrollDismissesKeyboard(.interactively)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
                VStack(spacing: 8) {
                    if let song = store.current { miniPlayer(song) }
                    if let error = store.playbackError {
                        HStack { Text(error).font(.caption).lineLimit(3); Spacer(); Button { store.playbackError = nil } label: { Image(systemName: "xmark.circle.fill") } }
                            .padding(8).background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                    }
                    HStack(spacing: 4) {
                        tabButton(0, "house.fill", "Accueil")
                        tabButton(1, "magnifyingglass", "Recherche")
                        tabButton(2, "music.note.list", "Bibliothèque")
                    }.padding(5).background { Capsule().fill(.ultraThinMaterial).allowsHitTesting(false) }
                        .overlay { Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 1).allowsHitTesting(false) }
                }.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 5)
                    .background { Color(red: 0.10, green: 0.06, blue: 0.17).ignoresSafeArea(edges: .bottom).allowsHitTesting(false) }
                    .layoutPriority(1)
            }
        }
        .sheet(isPresented: $expanded) { if let song = store.current { fullPlayer(song) } }
        .sheet(isPresented: $showSettings) { settings }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.audio, .folder], allowsMultipleSelection: true) { result in
            switch result { case .success(let urls): Task { await store.importAudio(urls) }; case .failure(let error): store.playbackError = error.localizedDescription }
        }
        .task { UserDefaults.standard.removeObject(forKey: "listn.youtube.apiKey"); load("") }
    }
    var home: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Good vibes.").font(.largeTitle.bold())
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 28).fill(LinearGradient(colors: [purple, pink, orange], startPoint: .topLeading, endPoint: .bottomTrailing))
                Circle().fill(orange.opacity(0.85)).frame(width: 122).blur(radius: 3).frame(maxWidth: .infinity, alignment: .trailing).padding(.trailing, 18)
                VStack(alignment: .leading, spacing: 10) {
                    Text("FEEL EVERY SOUND.").font(.caption2.weight(.heavy)).tracking(3)
                    Text("Sunset\nsessions.").font(.system(size: 42, weight: .black)).tracking(-2)
                    Button { term = "sunset"; tab = 1; load(term) } label: { Label("Explorer", systemImage: "magnifyingglass").padding(12) }.glassEffect(.regular.interactive(), in: .capsule)
                }.padding(22)
            }.frame(height: 220).clipShape(RoundedRectangle(cornerRadius: 28))
            if !store.songs.isEmpty {
                Text("À écouter").font(.title2.bold())
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 14) {
                        ForEach(Array(store.songs.prefix(10))) { song in
                            Button { Task { await store.play(song, queue: store.songs) } } label: {
                                VStack(alignment: .leading, spacing: 5) { cover(song, size: 130); Text(song.title).font(.subheadline.bold()).lineLimit(1); Text(song.artistName).font(.caption).foregroundStyle(.secondary).lineLimit(1) }.frame(width: 130, alignment: .leading)
                            }.buttonStyle(.plain)
                        }
                    }
                }
            }
            catalogSections
        }
    }
    var searchView: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Recherche.").font(.largeTitle.bold())
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Artistes, titres…", text: $term).submitLabel(.search).onSubmit { load(term) }
                Button { load(term) } label: { Image(systemName: "arrow.right.circle.fill").font(.title2) }
            }.padding(16).glassEffect(.regular, in: .capsule)
            if !localMatches.isEmpty { Text("Mes fichiers").font(.title2.bold()); songRows(localMatches) }
            catalogSections
        }
    }
    var catalogSections: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Audius · streaming").font(.title2.bold())
            Text(store.message).font(.caption).foregroundStyle(.secondary)
            songRows(store.songs)
            if store.busy { ProgressView().frame(maxWidth: .infinity) }
            else {
                if store.hasMore { Button { Task { await store.loadMore() } } label: { Label("Autres titres", systemImage: "arrow.down.circle") }.buttonStyle(.bordered) }
                Button { load(tab == 0 ? "" : term) } label: { Label("Actualiser", systemImage: "arrow.clockwise") }.buttonStyle(.bordered)
            }
            if !jamendoID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text("Jamendo · streaming").font(.title2.bold())
                Text(jamendo.message).font(.caption).foregroundStyle(.secondary)
                songRows(jamendo.songs)
                if jamendo.loading { ProgressView() }
                else if jamendo.hasMore { Button("Autres titres Jamendo") { Task { await jamendo.loadMore() } }.buttonStyle(.bordered) }
            }
            if !store.busy && !jamendo.loading && store.songs.isEmpty && jamendo.songs.isEmpty {
                Text("Aucun morceau accessible dans les sources actives. Essaie un autre titre ou importe tes fichiers audio.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
    var library: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Ta bibliothèque.").font(.largeTitle.bold())
            Button { importing = true } label: { Label("Importer fichiers ou dossiers", systemImage: "square.and.arrow.down").padding(12).frame(maxWidth: .infinity) }.glassEffect(.regular.interactive(), in: .capsule).disabled(store.importingAudio)
            if store.importingAudio { ProgressView() }
            if !store.importMessage.isEmpty { Text(store.importMessage).font(.caption).foregroundStyle(.secondary) }
            Text("Mes fichiers · \(store.localSongs.count)").font(.title2.bold())
            if !store.localSongs.isEmpty {
                Toggle("Classer par artiste et album", isOn: $groupByAlbum).tint(pink)
                Button { if let first = store.localSongs.first { Task { await store.play(first, queue: store.localSongs) } } } label: { Label("Tout lire", systemImage: "play.fill") }.buttonStyle(.borderedProminent).tint(pink)
            }
            if groupByAlbum {
                let groups = Dictionary(grouping: store.localSongs) { $0.artistName + " · " + ($0.album ?? "Album inconnu") }
                ForEach(groups.keys.sorted(), id: \.self) { key in
                    DisclosureGroup(key) { songRows(groups[key] ?? []) }
                }
            } else { songRows(store.localSongs) }
            Text("Favoris").font(.title2.bold()); songRows(store.saved)
            if store.favorites.isEmpty { Text("Aucun favori pour l’instant.").foregroundStyle(.secondary) }
        }
    }
    func songRows(_ songs: [Song]) -> some View {
        LazyVStack(spacing: 10) {
            ForEach(songs) { song in
                HStack(spacing: 10) {
                    Button { Task { await store.play(song, queue: songs) } } label: {
                        HStack(spacing: 12) {
                            cover(song, size: 56)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(song.title).font(.headline).lineLimit(1)
                                Text(song.artistName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                                Text(song.source).font(.caption2).foregroundStyle(pink)
                            }; Spacer(minLength: 4); Image(systemName: store.current?.id == song.id && store.playing ? "waveform" : "play.circle.fill").font(.title2)
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button { store.toggleFavorite(song) } label: { Image(systemName: store.favorites.contains(song.id) ? "heart.fill" : "heart").foregroundStyle(pink).frame(width: 44, height: 44).contentShape(Rectangle()) }.buttonStyle(.plain)
                }.padding(8).background(.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 17))
            }
        }
    }
    private func coverPlaceholder(_ size: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: size * 0.17).fill(LinearGradient(colors: [pink.opacity(0.8), purple], startPoint: .topLeading, endPoint: .bottomTrailing)).overlay(Image(systemName: "music.note").font(.system(size: size * 0.33, weight: .semibold)))
    }
    @ViewBuilder func cover(_ song: Song, size: CGFloat) -> some View {
        Group {
            if let local = store.localCover(song) { Image(uiImage: local).resizable().scaledToFill() }
            else if let url = song.coverURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image): image.resizable().scaledToFill()
                    case .empty: coverPlaceholder(size).overlay(ProgressView())
                    case .failure: coverPlaceholder(size)
                    @unknown default: coverPlaceholder(size)
                    }
                }
            } else { coverPlaceholder(size) }
        }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.17))
    }
    func tabButton(_ index: Int, _ icon: String, _ label: String) -> some View {
        Button { switchTab(index) } label: {
            VStack(spacing: 4) { Image(systemName: icon).font(.system(size: 19)); Text(label).font(.caption2.weight(.medium)) }.frame(maxWidth: .infinity, minHeight: 52)
                .foregroundStyle(tab == index ? pink : .white).background(tab == index ? .white.opacity(0.12) : .clear, in: Capsule()).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(tab == index ? .isSelected : [])
    }
    func miniPlayer(_ song: Song) -> some View {
        HStack(spacing: 10) {
            Button { expanded = true } label: { HStack { cover(song, size: 44); VStack(alignment: .leading) { Text(song.title).font(.headline).lineLimit(1); Text(song.artistName).font(.caption).foregroundStyle(.secondary).lineLimit(1) }; Spacer() }.contentShape(Rectangle()) }.buttonStyle(.plain)
            if store.loadingAudio { ProgressView() }
            Button { Task { await store.togglePlayback() } } label: { Image(systemName: store.playing || store.loadingAudio ? "pause.fill" : "play.fill").font(.title2).frame(width: 44, height: 44) }.buttonStyle(.plain)
            Button { Task { await store.next() } } label: { Image(systemName: "forward.end.fill").frame(width: 36, height: 44) }.buttonStyle(.plain)
        }.padding(10).glassEffect(.regular, in: .rect(cornerRadius: 24))
    }
    private func clock(_ value: Double) -> String {
        let sec = value.isFinite && value >= 0 && value < Double(Int.max) ? Int(value) : 0
        return "\(sec / 60):" + String(format: "%02d", Int32(sec % 60))
    }
    func fullPlayer(_ song: Song) -> some View {
        ZStack { background; VStack(spacing: 18) {
            Capsule().fill(.white.opacity(0.4)).frame(width: 36, height: 5).padding(.top)
            Text("EN COURS · " + song.source.uppercased()).font(.caption.bold()).tracking(2)
            GeometryReader { proxy in cover(song, size: min(proxy.size.width, proxy.size.height)).frame(maxWidth: .infinity, maxHeight: .infinity)
                .gesture(DragGesture(minimumDistance: 45).onEnded { value in
                    guard abs(value.translation.width) > abs(value.translation.height) else { return }
                    Task { if value.translation.width < -45 { await store.next() } else if value.translation.width > 45 { await store.previous() } }
                })
            }
            Text(song.title).font(.title.bold()).multilineTextAlignment(.center).lineLimit(2)
            Text(song.artistName).foregroundStyle(.secondary)
            Slider(value: Binding(get: { min(store.elapsed, max(1, store.total)) }, set: { store.seek($0) }), in: 0...max(1, store.total)).tint(pink).disabled(store.total <= 0)
            HStack { Text(clock(store.elapsed)); Spacer(); Text(clock(store.total)) }.font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            if let error = store.playbackError { Text(error).font(.caption).foregroundStyle(pink) }
            HStack(spacing: 20) {
                Button { Task { await store.previous() } } label: { Image(systemName: "backward.end.fill").font(.title2).padding(12) }
                Button { Task { await store.togglePlayback() } } label: { Image(systemName: store.playing || store.loadingAudio ? "pause.fill" : "play.fill").font(.largeTitle).padding(23) }.glassEffect(.regular.interactive(), in: .circle)
                Button { Task { await store.next() } } label: { Image(systemName: "forward.end.fill").font(.title2).padding(12) }
                Button { store.toggleFavorite(song) } label: { Image(systemName: store.favorites.contains(song.id) ? "heart.fill" : "heart").foregroundStyle(pink).font(.title2) }
            }.buttonStyle(.plain)
            HStack(spacing: 28) {
                Button { store.toggleShuffle() } label: { Image(systemName: "shuffle").foregroundStyle(store.shuffleEnabled ? pink : .white) }.accessibilityLabel("Lecture aléatoire")
                Button { store.cycleRepeat() } label: { Image(systemName: store.repeatMode == 2 ? "repeat.1" : "repeat").foregroundStyle(store.repeatMode == 0 ? .white : pink) }.accessibilityLabel("Répétition")
                Button { showQueue = true } label: { Image(systemName: "list.bullet").foregroundStyle(.white) }.accessibilityLabel("File d’attente")
            }.font(.title2).buttonStyle(.plain).padding(.bottom, 12)
        }.padding(24) }
        .sheet(isPresented: $showQueue) {
            NavigationStack {
                List {
                    ForEach(Array(store.playQueue.enumerated()), id: \.offset) { index, item in
                        Button { Task { await store.chooseQueueItem(index); showQueue = false } } label: {
                            HStack { cover(item, size: 44); VStack(alignment: .leading) { Text(item.title).lineLimit(1); Text(item.artistName).font(.caption).foregroundStyle(.secondary) }; Spacer(); if index == store.queueIndex { Image(systemName: "waveform").foregroundStyle(pink) } }
                        }.buttonStyle(.plain)
                    }
                }.navigationTitle("File d’attente").toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { showQueue = false } } }
            }
        }
    }
    var settings: some View {
        NavigationStack {
            Form {
                Section("À propos") { LabeledContent("Version", value: version); LabeledContent("Build", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—") }
                Section("Sources") { Text("Audius : titres accessibles en lecture native. Aucun compte YouTube requis."); Text("Fichiers audio : import depuis Fichiers et écoute hors connexion.") }
                Section("Jamendo facultatif") { TextField("Client ID Jamendo", text: $jamendoID).textInputAutocapitalization(.never).autocorrectionDisabled(); Link("Obtenir un identifiant", destination: URL(string: "https://devportal.jamendo.com/")!); Text("Usage personnel selon les conditions de Jamendo.").font(.caption) }
            }.navigationTitle("Réglages").toolbar { ToolbarItem(placement: .confirmationAction) { Button("OK") { showSettings = false; if tab != 2 { load(tab == 0 ? "" : term) } } } }
        }
    }
}
