import Foundation
import FirebaseFirestore
import Combine
import FirebaseAuth

private func parseBpmFromDict(_ dict: [String: Any]) -> Double? {
    for key in ["bpm", "tempo"] {
        if let v = dict[key] as? Double { return v }
        if let v = dict[key] as? Int { return Double(v) }
        if let v = dict[key] as? String, let d = Double(v) { return d }
    }
    return nil
}

private func parseTrackPathFromDict(_ dict: [String: Any]) -> String {
    for key in ["path", "url", "normalizedUrl", "fileUrl", "downloadUrl"] {
        if let s = dict[key] as? String {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
    }
    return ""
}

struct SongTrack: Identifiable, Codable {
    var id: String
    var path: String
    var name: String?
}

struct Song: Identifiable, Codable {
    var id: String
    var name: String
    var artist: String?
    var key: String?
    var tracks: [SongTrack]?
    var bpm: Double?
}

struct Setlist: Identifiable, Codable {
    var id: String
    var name: String
    var songs: [Song]?
}

private struct CachedLyricsPayload: Codable {
    let lyrics: String?
    let chords: String?
}

class DataStore: ObservableObject {
    @Published var setlists: [Setlist] = []
    @Published var activeSetlistId: String? = nil {
        didSet {
            if let id = activeSetlistId {
                UserDefaults.standard.set(id, forKey: "zion_active_setlist_id")
            }
        }
    }
    @Published var isLoading: Bool = false
    
    var activeSetlist: Setlist? {
        if let id = activeSetlistId, let found = setlists.first(where: { $0.id == id }) {
            return found
        }
        return setlists.first
    }
    
    private let db = Firestore.firestore()
    private var listener: ListenerRegistration?
    private let fileManager = FileManager.default
    
    private var documentsURL: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    
    private var setlistsCacheURL: URL {
        documentsURL.appendingPathComponent("zion_setlists_cache.json")
    }
    
    private var lyricsCacheDirURL: URL {
        let dir = documentsURL.appendingPathComponent("ZionLyrics", isDirectory: true)
        if !fileManager.fileExists(atPath: dir.path) {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }
    
    init() {
        self.activeSetlistId = UserDefaults.standard.string(forKey: "zion_active_setlist_id")
        loadCachedSetlists()
    }
    
    // Instant local boot: load last saved setlists from Documents before Firestore responds
    private func loadCachedSetlists() {
        guard let data = try? Data(contentsOf: setlistsCacheURL),
              let cached = try? JSONDecoder().decode([Setlist].self, from: data),
              !cached.isEmpty else {
            return
        }
        self.setlists = cached
        if self.activeSetlistId == nil || !cached.contains(where: { $0.id == self.activeSetlistId }) {
            self.activeSetlistId = cached.first?.id
        }
    }
    
    private func saveSetlistsCache(_ list: [Setlist]) {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            if let data = try? JSONEncoder().encode(list) {
                try? data.write(to: self.setlistsCacheURL, options: .atomic)
            }
        }
    }
    
    func startListeningToSetlists() {
        guard let uid = Auth.auth().currentUser?.uid else {
            self.isLoading = false
            return
        }
        // Only show loading spinner if we don't already have locally cached setlists
        if self.setlists.isEmpty {
            self.isLoading = true
        }
        
        // Firestore field in Zion Stage is 'userId'
        let query = db.collection("setlists")
            .whereField("userId", isEqualTo: uid)
        
        listener?.remove()
        listener = query.addSnapshotListener { [weak self] snapshot, error in
            guard let self = self else { return }
            self.isLoading = false
            
            if let error = error {
                print("[DataStore] Error fetching setlists: \(error.localizedDescription)")
                return
            }
            
            guard let docs = snapshot?.documents else { return }
            
            let parsedSetlists: [Setlist] = docs.compactMap { doc -> Setlist? in
                let data = doc.data()
                let name = data["name"] as? String ?? "Setlist Sin Nombre"
                
                var parsedSongs: [Song] = []
                if let songsArray = data["songs"] as? [[String: Any]] {
                    for sData in songsArray {
                        let sId = sData["id"] as? String ?? UUID().uuidString
                        let sName = sData["name"] as? String ?? (sData["title"] as? String ?? "Canción")
                        let sArtist = sData["artist"] as? String
                        let sKey = sData["key"] as? String
                        let sBpm = parseBpmFromDict(sData)
                        
                        var parsedTracks: [SongTrack] = []
                        var seenTrackIds = Set<String>()
                        if let tracksArray = sData["tracks"] as? [[String: Any]] {
                            for (tIdx, tData) in tracksArray.enumerated() {
                                let tName = (tData["name"] as? String ?? (tData["title"] as? String ?? "Track \(tIdx + 1)"))
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                if tName == "__PreviewMix" || (tData["isWaveformSource"] as? Bool == true) {
                                    continue
                                }
                                let trimmedPath = parseTrackPathFromDict(tData)
                                guard !trimmedPath.isEmpty else { continue }
                                
                                let rawId = (tData["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                                var uniqueId = rawId.isEmpty ? "\(sId)_\(tName)_\(tIdx)" : rawId
                                if seenTrackIds.contains(uniqueId) {
                                    uniqueId = "\(sId)_\(tName)_\(tIdx)"
                                }
                                seenTrackIds.insert(uniqueId)
                                parsedTracks.append(SongTrack(id: uniqueId, path: trimmedPath, name: tName))
                            }
                        }
                        parsedSongs.append(Song(id: sId, name: sName, artist: sArtist, key: sKey, tracks: parsedTracks, bpm: sBpm))
                    }
                }
                
                return Setlist(id: doc.documentID, name: name, songs: parsedSongs)
            }
            
            self.setlists = parsedSetlists
            self.saveSetlistsCache(parsedSetlists)
            
            // Auto select first setlist if none selected or previous was deleted
            if self.activeSetlistId == nil || !parsedSetlists.contains(where: { $0.id == self.activeSetlistId }) {
                self.activeSetlistId = parsedSetlists.first?.id
            }
            
            // Auto background-preload the active setlist (stems + real waveforms)
            if let targetSetlist = self.activeSetlist {
                DispatchQueue.main.async {
                    DownloadManager.shared.downloadSetlist(
                        setlist: targetSetlist,
                        prioritizingAfter: AudioEngineViewModel.shared.currentSong?.id
                    )
                }
            }
        }
    }
    
    func createSetlist(name: String) {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let docRef = db.collection("setlists").document()
        let newId = docRef.documentID
        let newDoc: [String: Any] = [
            "name": name,
            "userId": uid,
            "songs": [],
            "createdAt": FieldValue.serverTimestamp()
        ]
        docRef.setData(newDoc) { [weak self] error in
            if error == nil {
                DispatchQueue.main.async {
                    self?.activeSetlistId = newId
                }
            }
        }
    }
    
    func deleteSetlist(id: String) {
        db.collection("setlists").document(id).delete()
        DispatchQueue.main.async {
            self.setlists.removeAll { $0.id == id }
            if self.activeSetlistId == id {
                self.activeSetlistId = self.setlists.first?.id
            }
            self.saveSetlistsCache(self.setlists)
        }
    }
    
    func addSongToSetlist(song: Song, setlistId: String? = nil) {
        let targetId = setlistId ?? activeSetlistId ?? setlists.first?.id
        guard let targetId = targetId else { return }
        
        if song.tracks == nil || song.tracks?.isEmpty == true {
            db.collection("songs").document(song.id).getDocument { [weak self] docSnap, _ in
                if let docSnap = docSnap, docSnap.exists, let data = docSnap.data() {
                    let fullSong = self?.parseSongFromDict(id: docSnap.documentID, data: data) ?? song
                    self?.performAddSongToSetlist(song: fullSong, targetId: targetId)
                } else {
                    self?.performAddSongToSetlist(song: song, targetId: targetId)
                }
            }
        } else {
            performAddSongToSetlist(song: song, targetId: targetId)
        }
    }
    
    private func parseSongFromDict(id: String, data: [String: Any]) -> Song {
        let sName = data["name"] as? String ?? (data["title"] as? String ?? "Canción")
        let sArtist = data["artist"] as? String
        let sKey = data["key"] as? String
        let sBpm = parseBpmFromDict(data)
        
        var parsedTracks: [SongTrack] = []
        var seenTrackIds = Set<String>()
        
        // 1. Array format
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
            let trimmedPath = parseTrackPathFromDict(tData)
            guard !trimmedPath.isEmpty else { continue }
            
            let rawId = (tData["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var uniqueId = rawId.isEmpty ? "\(id)_\(tName)_\(tIdx)" : rawId
            if seenTrackIds.contains(uniqueId) {
                uniqueId = "\(id)_\(tName)_\(tIdx)"
            }
            seenTrackIds.insert(uniqueId)
            parsedTracks.append(SongTrack(id: uniqueId, path: trimmedPath, name: tName))
        }
        
        // 2. Dictionary format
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
                    let trimmedPath = parseTrackPathFromDict(tData)
                    guard !trimmedPath.isEmpty else { continue }
                    let rawId = (tData["id"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    var uniqueId = rawId.isEmpty ? "\(id)_\(key)_\(idx)" : rawId
                    if seenTrackIds.contains(uniqueId) { uniqueId = "\(id)_\(key)_\(idx)" }
                    seenTrackIds.insert(uniqueId)
                    parsedTracks.append(SongTrack(id: uniqueId, path: trimmedPath, name: tName))
                } else if let tPath = val as? String {
                    let trimmedPath = tPath.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedPath.isEmpty {
                        let uniqueId = seenTrackIds.contains(key) ? "\(id)_\(key)_\(idx)" : key
                        seenTrackIds.insert(uniqueId)
                        parsedTracks.append(SongTrack(id: uniqueId, path: trimmedPath, name: key))
                    }
                }
            }
        }
        
        return Song(id: id, name: sName, artist: sArtist, key: sKey, tracks: parsedTracks, bpm: sBpm)
    }
    
    private func performAddSongToSetlist(song: Song, targetId: String) {
        let songDict: [String: Any] = [
            "id": song.id,
            "name": song.name,
            "artist": song.artist ?? "",
            "key": song.key ?? "C",
            "bpm": song.bpm ?? 120.0,
            "tracks": song.tracks?.map { ["id": $0.id, "path": $0.path, "url": $0.path, "name": $0.name ?? ""] } ?? []
        ]
        
        db.collection("setlists").document(targetId).updateData([
            "songs": FieldValue.arrayUnion([songDict])
        ]) { [weak self] error in
            if error != nil {
                self?.db.collection("setlists").document(targetId).setData([
                    "songs": FieldValue.arrayUnion([songDict])
                ], merge: true)
            }
        }
        
        // Trigger background download of stems + waveform immediately!
        DownloadManager.shared.downloadSongStems(song: song)
        
        DispatchQueue.main.async {
            if let idx = self.setlists.firstIndex(where: { $0.id == targetId }) {
                var updatedSongs = self.setlists[idx].songs ?? []
                if !updatedSongs.contains(where: { $0.id == song.id }) {
                    updatedSongs.append(song)
                    self.setlists[idx].songs = updatedSongs
                    self.saveSetlistsCache(self.setlists)
                }
            }
        }
    }
    
    func removeSongFromSetlist(songId: String, atIndex: Int? = nil, setlistId: String? = nil) {
        let targetId = setlistId ?? activeSetlistId ?? setlists.first?.id
        guard let targetId = targetId else { return }
        
        DispatchQueue.main.async {
            guard let idx = self.setlists.firstIndex(where: { $0.id == targetId }),
                  var songs = self.setlists[idx].songs else { return }
            
            var removed = false
            if let songIdx = songs.firstIndex(where: { $0.id == songId }) {
                songs.remove(at: songIdx)
                removed = true
            } else if let atIndex = atIndex, atIndex >= 0 && atIndex < songs.count {
                songs.remove(at: atIndex)
                removed = true
            }
            
            guard removed else { return }
            
            self.setlists[idx].songs = songs
            self.saveSetlistsCache(self.setlists)
            
            let updatedSongsDict: [[String: Any]] = songs.map { song in
                let trackDicts: [[String: Any]] = (song.tracks ?? []).map { tr in
                    [
                        "id": tr.id,
                        "path": tr.path,
                        "url": tr.path,
                        "name": tr.name ?? ""
                    ]
                }
                return [
                    "id": song.id,
                    "name": song.name,
                    "artist": song.artist ?? "",
                    "key": song.key ?? "C",
                    "bpm": song.bpm ?? 120.0,
                    "tracks": trackDicts
                ]
            }
            
            self.db.collection("setlists").document(targetId).updateData([
                "songs": updatedSongsDict
            ]) { [weak self] error in
                if let error = error {
                    print("[DataStore] updateData removeSong error: \(error.localizedDescription), trying setData merge")
                    self?.db.collection("setlists").document(targetId).setData([
                        "songs": updatedSongsDict
                    ], merge: true)
                }
            }
        }
    }
    
    func stopListening() {
        listener?.remove()
        listener = nil
    }
    
    // MARK: - Lyrics & Chords (with Local Offline Cache)
    private func lyricsFileURL(for songId: String) -> URL {
        let safeId = songId.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
        return lyricsCacheDirURL.appendingPathComponent("\(safeId).json")
    }
    
    func fetchLyrics(for songId: String, completion: @escaping (String?, String?) -> Void) {
        let cacheURL = lyricsFileURL(for: songId)
        
        // 1. Return local cache immediately if available
        if let data = try? Data(contentsOf: cacheURL),
           let cached = try? JSONDecoder().decode(CachedLyricsPayload.self, from: data) {
            completion(cached.lyrics, cached.chords)
        }
        
        // 2. Refresh from Firestore in background
        let saveAndComplete: (String?, String?) -> Void = { lyrics, chords in
            if lyrics != nil || chords != nil {
                let payload = CachedLyricsPayload(lyrics: lyrics, chords: chords)
                if let encoded = try? JSONEncoder().encode(payload) {
                    try? encoded.write(to: cacheURL, options: .atomic)
                }
            }
            completion(lyrics, chords)
        }
        
        db.collection("lyrics").whereField("songId", isEqualTo: songId).getDocuments { [weak self] snapshot, _ in
            if let doc = snapshot?.documents.first {
                let data = doc.data()
                let lyrics = data["lyrics"] as? String ?? (data["content"] as? String ?? (data["text"] as? String))
                let chords = data["chords"] as? String ?? (data["chordsText"] as? String)
                saveAndComplete(lyrics, chords)
                return
            }
            
            self?.db.collection("lyrics").document(songId).getDocument { docSnap, _ in
                if let docSnap = docSnap, docSnap.exists, let data = docSnap.data() {
                    let lyrics = data["lyrics"] as? String ?? (data["content"] as? String ?? (data["text"] as? String))
                    let chords = data["chords"] as? String ?? (data["chordsText"] as? String)
                    saveAndComplete(lyrics, chords)
                } else {
                    // Only send nil if we didn't have local cache
                    if !FileManager.default.fileExists(atPath: cacheURL.path) {
                        completion(nil, nil)
                    }
                }
            }
        }
    }
}
