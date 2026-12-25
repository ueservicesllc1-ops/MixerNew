import SwiftUI
import FirebaseFirestore
import FirebaseAuth

private final class GlobalCatalogCache {
    static let shared = GlobalCatalogCache()
    private let ttl: TimeInterval = 30 * 60 // 30 minutos
    private var cachedAt: Date?
    private var songs: [Song] = []
    
    func getIfFresh() -> [Song]? {
        guard let cachedAt = cachedAt,
              !songs.isEmpty,
              Date().timeIntervalSince(cachedAt) < ttl else {
            return nil
        }
        return songs
    }
    
    func save(_ list: [Song]) {
        guard !list.isEmpty else { return }
        self.songs = list
        self.cachedAt = Date()
    }
}

struct LibraryDrawerSheet: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var downloader = DownloadManager.shared
    
    @State private var libraryTab: String = "mine" // "mine" | "global"
    @State private var searchQuery: String = ""
    @State private var mySongs: [Song] = []
    @State private var globalSongs: [Song] = []
    @State private var isLoading: Bool = false
    @State private var addedSongIds: Set<String> = []
    
    var isEmbedded: Bool = false
    var canAccessGlobal: Bool = !ZionFeatureFlags.paidPlansEnabled
    var onAddSongToSetlist: ((Song) -> Void)? = nil
    
    private var effectiveGlobalAccess: Bool {
        !ZionFeatureFlags.paidPlansEnabled || canAccessGlobal
    }
    
    private let db = Firestore.firestore()
    
    var filteredSongs: [Song] {
        let base = (libraryTab == "global" && effectiveGlobalAccess) ? globalSongs : mySongs
        guard !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty else { return base }
        let q = searchQuery.lowercased()
        return base.filter {
            $0.name.lowercased().contains(q) ||
            ($0.artist ?? "").lowercased().contains(q)
        }
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("🎵 Pistas en la Nube")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundColor(Color.zionTextPrimary)
                Spacer()
                if !isEmbedded {
                    Button(action: { presentationMode.wrappedValue.dismiss() }) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundColor(Color.zionTextSecondary)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.zionPanel)
            
            // Tabs: Mi Librería vs Global (VIP only) + Search Input
            HStack(spacing: 8) {
                Button(action: { libraryTab = "mine" }) {
                    HStack(spacing: 4) {
                        Image(systemName: "music.note")
                        Text("Mi Librería (\(mySongs.count))")
                    }
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(libraryTab == "mine" ? Color.zionCyan : Color.zionPanelLight)
                    .foregroundColor(libraryTab == "mine" ? .black : Color.zionTextSecondary)
                    .cornerRadius(6)
                }
                
                if effectiveGlobalAccess {
                    Button(action: { libraryTab = "global" }) {
                        HStack(spacing: 4) {
                            Image(systemName: "globe")
                            Text("Global VIP (\(globalSongs.count))")
                        }
                        .font(.system(size: 12, weight: .bold))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(libraryTab == "global" ? Color.purple : Color.zionPanelLight)
                        .foregroundColor(libraryTab == "global" ? .white : Color.zionTextSecondary)
                        .cornerRadius(6)
                    }
                }
                
                // Search Input
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(Color.zionCyan)
                        .font(.system(size: 12))
                    
                    ZStack(alignment: .leading) {
                        if searchQuery.isEmpty {
                            Text(libraryTab == "mine" ? "Buscar en mi librería..." : "Buscar en Global VIP...")
                                .foregroundColor(Color(white: 0.7))
                                .font(.system(size: 12))
                        }
                        TextField("", text: $searchQuery)
                            .foregroundColor(.white)
                            .font(.system(size: 12, weight: .medium))
                            .accentColor(Color.zionCyan)
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }
                    
                    if !searchQuery.isEmpty {
                        Button(action: { searchQuery = "" }) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(Color.zionTextSecondary)
                                .font(.system(size: 12))
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color(red: 0.14, green: 0.19, blue: 0.29))
                .cornerRadius(6)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.zionCyan.opacity(0.35), lineWidth: 1)
                )
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.zionBackground)
            
            // Song List
            if isLoading {
                VStack {
                    Spacer()
                    ProgressView().progressViewStyle(CircularProgressViewStyle(tint: Color.zionCyan))
                    Text("Cargando canciones...")
                        .font(.caption)
                        .foregroundColor(Color.zionTextSecondary)
                        .padding(.top, 8)
                    Spacer()
                }
            } else if filteredSongs.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "music.note.slash")
                        .font(.title2)
                        .foregroundColor(Color.zionTextSecondary)
                    Text("No se encontraron canciones")
                        .font(.subheadline.bold())
                        .foregroundColor(Color.zionTextPrimary)
                    Spacer()
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(filteredSongs) { song in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(song.name)
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundColor(Color.zionTextPrimary)
                                    Text("\(song.artist ?? "Artista") • \(song.key ?? "C") • \(song.bpm != nil ? "\(Int(song.bpm!))" : "120") BPM")
                                        .font(.system(size: 11))
                                        .foregroundColor(Color.zionTextSecondary)
                                }
                                
                                Spacer()
                                
                                Button(action: {
                                    addedSongIds.insert(song.id)
                                    if let onAdd = onAddSongToSetlist {
                                        onAdd(song)
                                    } else {
                                        DownloadManager.shared.downloadSongStems(song: song)
                                    }
                                    // Solo cargar en la consola automáticamente si no hay ninguna canción cargada ni sonando.
                                    // Si ya hay una canción sonando (o cargada), descargar silenciosamente en segundo plano sin interrumpirla.
                                    let engine = AudioEngineViewModel.shared
                                    if !engine.isPlaying && engine.currentSong == nil,
                                       let tracks = song.tracks, !tracks.isEmpty {
                                        engine.loadSong(song)
                                    }
                                }) {
                                    HStack(spacing: 4) {
                                        Image(systemName: addedSongIds.contains(song.id) ? "checkmark" : "plus")
                                        Text(addedSongIds.contains(song.id) ? "Añadido" : "Añadir")
                                    }
                                    .font(.system(size: 11, weight: .bold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(addedSongIds.contains(song.id) ? Color.green : Color.zionCyan)
                                    .foregroundColor(addedSongIds.contains(song.id) ? .white : .black)
                                    .cornerRadius(6)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color.zionPanel)
                            .cornerRadius(8)
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.zionBorderSubtle, lineWidth: 1))
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
            }
        }
        .background(Color.zionBackground.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onAppear {
            if !effectiveGlobalAccess {
                libraryTab = "mine"
            }
            fetchSongs()
        }
    }
    
    private func fetchSongs(forceRefreshGlobal: Bool = false) {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        isLoading = true
        
        // 1. Mis canciones (propias del usuario)
        db.collection("songs")
            .whereField("userId", isEqualTo: uid)
            .getDocuments { snapshot, _ in
                if let docs = snapshot?.documents {
                    self.mySongs = docs
                        .compactMap { self.parseSong(doc: $0) }
                        .filter { ($0.tracks?.count ?? 0) > 0 }
                }
                
                guard self.effectiveGlobalAccess else {
                    self.globalSongs = []
                    self.isLoading = false
                    return
                }
                
                // Usar caché en memoria (30 min) para ahorrar lecturas de Firestore
                if !forceRefreshGlobal, let cached = GlobalCatalogCache.shared.getIfFresh() {
                    self.globalSongs = cached
                    self.isLoading = false
                    return
                }
                
                // 2. Catálogo Global VIP completo (paridad exacta con Android 2.0 y Web):
                //    tracks != null  +  isGlobal == true  +  forSale == true
                let group = DispatchGroup()
                let lock = NSLock()
                var mergedById: [String: Song] = [:]
                
                let mergeDocs: ([QueryDocumentSnapshot]?) -> Void = { docs in
                    guard let docs = docs else { return }
                    let parsed = docs
                        .compactMap { self.parseSong(doc: $0) }
                        .filter { ($0.tracks?.count ?? 0) > 0 }
                    lock.lock()
                    for s in parsed {
                        if let existing = mergedById[s.id] {
                            if (s.tracks?.count ?? 0) > (existing.tracks?.count ?? 0) {
                                mergedById[s.id] = s
                            }
                        } else {
                            mergedById[s.id] = s
                        }
                    }
                    lock.unlock()
                }
                
                group.enter()
                self.db.collection("songs")
                    .whereField("tracks", isNotEqualTo: NSNull())
                    .limit(to: 600)
                    .getDocuments { snap, _ in
                        mergeDocs(snap?.documents)
                        group.leave()
                    }
                
                group.enter()
                self.db.collection("songs")
                    .whereField("isGlobal", isEqualTo: true)
                    .limit(to: 400)
                    .getDocuments { snap, _ in
                        mergeDocs(snap?.documents)
                        group.leave()
                    }
                
                group.enter()
                self.db.collection("songs")
                    .whereField("forSale", isEqualTo: true)
                    .limit(to: 400)
                    .getDocuments { snap, _ in
                        mergeDocs(snap?.documents)
                        group.leave()
                    }
                
                group.notify(queue: .main) {
                    let sorted = mergedById.values.sorted {
                        $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                    }
                    self.globalSongs = sorted
                    GlobalCatalogCache.shared.save(sorted)
                    self.isLoading = false
                }
            }
    }
    
    private func parseBpm(_ data: [String: Any]) -> Double? {
        for key in ["bpm", "tempo"] {
            if let v = data[key] as? Double { return v }
            if let v = data[key] as? Int { return Double(v) }
            if let v = data[key] as? String, let d = Double(v) { return d }
        }
        return nil
    }
    
    private func parseTrackPath(_ dict: [String: Any]) -> String {
        for key in ["path", "url", "normalizedUrl", "fileUrl", "downloadUrl"] {
            if let s = dict[key] as? String {
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return ""
    }
    
    private func parseSong(doc: QueryDocumentSnapshot) -> Song? {
        let data = doc.data()
        let sId = doc.documentID
        let sName = data["name"] as? String ?? (data["title"] as? String ?? "Canción")
        let sArtist = data["artist"] as? String
        let sKey = data["key"] as? String
        let sBpm = parseBpm(data)
        
        var parsedTracks: [SongTrack] = []
        var seenTrackIds = Set<String>()
        
        let rawArray = (data["tracks"] as? [[String: Any]]) ??
                       (data["stems"] as? [[String: Any]]) ??
                       (data["audioFiles"] as? [[String: Any]]) ??
                       (data["files"] as? [[String: Any]]) ?? []
        
        for (tIdx, tData) in rawArray.enumerated() {
            let tName = (tData["name"] as? String ??
                        (tData["title"] as? String ??
                        (tData["type"] as? String ?? "Track \(tIdx + 1)")))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
            if tName == "__PreviewMix" || (tData["isWaveformSource"] as? Bool == true) {
                continue
            }
            let trimmedPath = parseTrackPath(tData)
            guard !trimmedPath.isEmpty else { continue }
            
            let rawId = (tData["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var uniqueId = rawId.isEmpty ? "\(sId)_\(tName)_\(tIdx)" : rawId
            if seenTrackIds.contains(uniqueId) {
                uniqueId = "\(sId)_\(tName)_\(tIdx)"
            }
            seenTrackIds.insert(uniqueId)
            parsedTracks.append(SongTrack(id: uniqueId, path: trimmedPath, name: tName))
        }
        
        if parsedTracks.isEmpty {
            let rawDict = (data["tracks"] as? [String: Any]) ?? (data["stems"] as? [String: Any]) ?? [:]
            for (idx, entry) in rawDict.enumerated() {
                let key = entry.key
                let val = entry.value
                if key == "__PreviewMix" { continue }
                if let tData = val as? [String: Any] {
                    let tName = (tData["name"] as? String ?? (tData["title"] as? String ?? key))
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if tName == "__PreviewMix" || (tData["isWaveformSource"] as? Bool == true) { continue }
                    let trimmedPath = parseTrackPath(tData)
                    guard !trimmedPath.isEmpty else { continue }
                    let rawId = (tData["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    var uniqueId = rawId.isEmpty ? "\(sId)_\(key)_\(idx)" : rawId
                    if seenTrackIds.contains(uniqueId) { uniqueId = "\(sId)_\(key)_\(idx)" }
                    seenTrackIds.insert(uniqueId)
                    parsedTracks.append(SongTrack(id: uniqueId, path: trimmedPath, name: tName))
                } else if let tPath = val as? String {
                    let trimmedPath = tPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedPath.isEmpty {
                        let uniqueId = seenTrackIds.contains(key) ? "\(sId)_\(key)_\(idx)" : key
                        seenTrackIds.insert(uniqueId)
                        parsedTracks.append(SongTrack(id: uniqueId, path: trimmedPath, name: key))
                    }
                }
            }
        }
        
        return Song(id: sId, name: sName, artist: sArtist, key: sKey, tracks: parsedTracks, bpm: sBpm)
    }
}
