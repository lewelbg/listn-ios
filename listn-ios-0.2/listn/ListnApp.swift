import SwiftUI
import Combine
import AVFoundation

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
    var artistName: String { user.name }
    enum CodingKeys: String, CodingKey {
        case id, title, user, artwork, duration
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
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(title, forKey: .title)
        try c.encode(user, forKey: .user)
        try c.encodeIfPresent(artwork, forKey: .artwork)
        try c.encodeIfPresent(isStreamable, forKey: .isStreamable)
        try c.encodeIfPresent(duration, forKey: .duration)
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
        let token = UUID(); requestID = token; busy = true
        defer { if requestID == token { busy = false } }
        let query = term.trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents(string: "https://api.audius.co/v1/tracks/" + (query.isEmpty ? "trending" : "search"))!
        components.queryItems = [URLQueryItem(name: "limit", value: "25"), URLQueryItem(name: "app_name", value: "listn-ios")]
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
            var seen = Set<String>()
            songs = result.data.filter { $0.isStreamable == true && seen.insert($0.id).inserted }
            if songs.isEmpty && result.skipped > 0 {
                message = "Aucun titre compatible · \(result.skipped) entrée(s) illisible(s)."
            } else {
                message = songs.isEmpty ? "Aucun titre accessible trouvé." : "\(songs.count) titres accessibles · Audius"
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
        guard let url = components.url else { return }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let item = AVPlayerItem(url: url)
            player.replaceCurrentItem(with: item); current = song
            statusObservation = item.publisher(for: \.status).receive(on: DispatchQueue.main).sink { [weak self] status in
                Task { @MainActor in if status == .failed { self?.message = "Lecture indisponible : piste réservée ou erreur réseau." } }
            }
            player.play(); message = "En cours : \(song.title) · Audius"
        } catch { message = error.localizedDescription }
    }
    func togglePlayback() async {
        if player.timeControlStatus == .paused { player.play() } else { player.pause() }
    }
    func toggleFavorite(_ song: Song) {
        if favorites.contains(song.id) { saved.removeAll { $0.id == song.id } }
        else { saved.append(song) }
        favorites = Set(saved.map(\.id))
        if let data = try? JSONEncoder().encode(saved) { UserDefaults.standard.set(data, forKey: "listn.audius.favorites") }
    }
    func favoriteSongs() async { requestID = UUID(); busy = false; songs = saved }
}

struct ContentView: View {
    @StateObject private var store = MusicStore()
    @State private var tab = 0
    @State private var term = ""
    @State private var expanded = false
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
            background
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack {
                        Text("listn.").font(.system(size: 48, weight: .black, design: .rounded)).tracking(-4)
                            .foregroundStyle(LinearGradient(colors: [orange, pink, purple], startPoint: .leading, endPoint: .trailing))
                        Spacer()
                        Button { Task { await store.connect() } } label: { Image(systemName: store.authorized ? "checkmark.circle.fill" : "person.crop.circle").font(.title2).padding(10) }
                            .glassEffect(.regular.interactive(), in: .circle)
                            .accessibilityLabel("Actualiser Audius")
                    }
                    if tab == 0 { home }
                    if tab == 1 { searchView }
                    if tab == 2 { Text("Tes favoris.").font(.largeTitle.bold()); songList }
                    Text(store.message).font(.footnote).foregroundStyle(.secondary)
                }.padding(20)
            }.scrollIndicators(.hidden)
        }
        .safeAreaInset(edge: .bottom, spacing: 10) {
            VStack(spacing: 10) {
                if let song = store.current { miniPlayer(song) }
                GlassEffectContainer(spacing: 12) {
                    HStack(spacing: 6) {
                        tabButton(0, "house.fill", "Accueil")
                        tabButton(1, "magnifyingglass", "Recherche")
                        tabButton(2, "heart.fill", "Favoris")
                    }.padding(6).glassEffect(.regular, in: .capsule)
                }
            }.padding(.horizontal, 16).padding(.bottom, 5)
        }
        .sheet(isPresented: $expanded) { if let song = store.current { fullPlayer(song) } }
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
                    Button { tab = 1; term = "sunset"; Task { if !store.authorized { await store.connect() }; await store.search(term) } } label: {
                        Label("Explorer", systemImage: "play.fill").font(.headline).padding(12)
                    }.glassEffect(.regular.interactive(), in: .capsule)
                }.padding(22)
            }.frame(height: 245).clipShape(RoundedRectangle(cornerRadius: 30))
            Text("Ton mood.").font(.title2.bold())
            HStack {
                ForEach(["Chill", "Énergie", "Focus"], id: \.self) { mood in
                    Button(mood) { tab = 1; term = mood; Task { if !store.authorized { await store.connect() }; await store.search(mood) } }
                        .padding(12).frame(maxWidth: .infinity).glassEffect(.regular.interactive(), in: .capsule)
                }
            }
            Text("Tendances · Audius").font(.title2.bold()); songList
        }
    }
    var searchView: some View {
        VStack(alignment: .leading, spacing: 15) {
            Text("Découvrir.").font(.largeTitle.bold())
            HStack {
                Image(systemName: "magnifyingglass")
                TextField("Artistes, titres…", text: $term).submitLabel(.search).onSubmit { Task { await store.search(term) } }
                Button { Task { if !store.authorized { await store.connect() }; await store.search(term) } } label: { Image(systemName: "arrow.right.circle.fill").font(.title2) }
            }.padding(16).glassEffect(.regular, in: .capsule)
            if store.busy { ProgressView() }
            songList
        }
    }
    var songList: some View {
        LazyVStack(spacing: 12) {
            ForEach(store.songs, id: \.id) { song in
                HStack(spacing: 12) {
                    Button { Task { await store.play(song) } } label: {
                        HStack(spacing: 12) {
                            cover(song, size: 52)
                            VStack(alignment: .leading) { Text(song.title).font(.headline).lineLimit(1); Text(song.artistName).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Button { store.toggleFavorite(song); if tab == 2 { Task { await store.favoriteSongs() } } } label: { Image(systemName: store.favorites.contains(song.id) ? "heart.fill" : "heart").foregroundStyle(pink).padding(7) }
                }.padding(10).background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 18))
            }
        }
    }
    @ViewBuilder func cover(_ song: Song, size: CGFloat) -> some View {
        if let url = song.coverURL { AsyncImage(url: url) { image in image.resizable().scaledToFill() } placeholder: { Rectangle().fill(purple.opacity(0.35)).overlay(ProgressView()) }.frame(width: size, height: size).clipShape(RoundedRectangle(cornerRadius: size * 0.17)) }
        else { RoundedRectangle(cornerRadius: size * 0.17).fill(LinearGradient(colors: [pink, purple], startPoint: .top, endPoint: .bottom)).frame(width: size, height: size).overlay(Image(systemName: "music.note")) }
    }
    func tabButton(_ index: Int, _ icon: String, _ label: String) -> some View {
        Button { tab = index; if index == 0 { Task { await store.search("") } } else if index == 2 { store.songs = []; Task { await store.favoriteSongs() } } else if index == 1 { store.songs = []; Task { await store.search(term) } } } label: {
            VStack(spacing: 4) { Image(systemName: icon).font(.system(size: 19)); Text(label).font(.caption2.weight(.medium)) }.frame(maxWidth: .infinity).padding(.vertical, 9)
                .foregroundStyle(tab == index ? pink : .white).background(tab == index ? .white.opacity(0.10) : .clear, in: Capsule())
        }.buttonStyle(.plain)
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
