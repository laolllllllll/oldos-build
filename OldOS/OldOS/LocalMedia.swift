//
//  LocalMedia.swift
//  OldOS
//
//  Drop-in replacements for the system media library types so that the iPod
//  reads audio from Documents/music and Photos reads images from
//  Documents/photos (or Documents/com.apple.photos) instead of the system
//  photo / music libraries.
//

import Foundation
import AVFoundation
import UIKit
import CoreLocation

// MARK: - Playback enums

enum DocPlaybackState: Int {
    case stopped = 0
    case playing = 1
    case paused = 2
}

enum DocShuffleMode: Int {
    case off = 0
    case songs = 1
    case albums = 2
}

enum DocRepeatMode: Int {
    case off = 0
    case one = 1
    case all = 2
}

// MARK: - Predicate shims

enum DocProperty {
    case albumPersistentID
    case artistPersistentID
    case isCloudItem
    case playlistName
}

enum DocComparisonType {
    case equalTo
    case notEqualTo
}

struct DocPredicate {
    let value: Any?
    let property: DocProperty
    let comparisonType: DocComparisonType

    init(value newValue: Any?, forProperty: DocProperty, comparisonType: DocComparisonType = .equalTo) {
        self.value = newValue
        self.property = forProperty
        self.comparisonType = comparisonType
    }
}

// MARK: - Media item

final class DocArtwork {
    private let source: UIImage?
    init(_ image: UIImage?) { source = image }
    func image(at size: CGSize) -> UIImage? { source }
}

struct DocMediaItem: Hashable {
    let url: URL
    let title: String?
    let artist: String?
    let albumTitle: String?
    let albumPersistentID: UInt64
    let artistPersistentID: UInt64
    let playbackDuration: TimeInterval
    let artwork: DocArtwork?
    let persistentID: UInt64

    var assetURL: URL? { url }
    var albumTrackNumber: Int { 0 }
    var rating: Int? { nil }
    var isCloudItem: Bool { false }
    var hasProtectedAsset: Bool { false }
    func responds(to aSelector: Selector!) -> Bool { false }

    func value(forProperty property: Any) -> Any? {
        if let key = property as? String {
            if key == "year" { return nil }
            return nil
        }
        if let property = property as? DocProperty {
            switch property {
            case .albumPersistentID: return albumPersistentID
            case .artistPersistentID: return artistPersistentID
            case .isCloudItem: return false
            case .playlistName: return nil
            }
        }
        return nil
    }

    static func == (lhs: DocMediaItem, rhs: DocMediaItem) -> Bool {
        lhs.persistentID == rhs.persistentID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(persistentID)
    }
}

// MARK: - Collection

struct DocCollection: Hashable {
    var items: [DocMediaItem]?
    var representativeItem: DocMediaItem?
    var persistentID: UInt64
    var playlistName: String?

    init() {
        items = []
        representativeItem = nil
        persistentID = 0
        playlistName = nil
    }

    init(items tracks: [DocMediaItem]) {
        self.items = tracks
        self.representativeItem = tracks.first
        self.persistentID = tracks.first?.albumPersistentID ?? 0
        self.playlistName = nil
    }

    func value(forProperty property: DocProperty) -> Any? {
        switch property {
        case .playlistName: return playlistName
        case .albumPersistentID: return representativeItem?.albumPersistentID
        case .artistPersistentID: return representativeItem?.artistPersistentID
        case .isCloudItem: return false
        }
    }

    static func == (lhs: DocCollection, rhs: DocCollection) -> Bool {
        lhs.persistentID == rhs.persistentID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(persistentID)
        hasher.combine(items?.count ?? 0)
    }
}

// MARK: - Query shim

final class DocQuery {
    enum Kind {
        case songs
        case albums
        case artists
        case playlists
    }

    let kind: Kind
    var predicate: DocPredicate?

    init(kind: Kind) {
        self.kind = kind
    }

    func addFilterPredicate(_ predicate: DocPredicate) {
        self.predicate = predicate
    }

    var items: [DocMediaItem]? {
        guard kind == .songs else { return nil }
        return DocLibrary.shared.filteredSongs(predicate)
    }

    var collections: [DocCollection]? {
        switch kind {
        case .albums:
            return DocLibrary.shared.filteredAlbums(predicate)
        case .artists:
            return DocLibrary.shared.artists
        case .playlists:
            return DocLibrary.shared.playlists
        case .songs:
            return nil
        }
    }
}

// MARK: - Library

final class DocLibrary {
    static let shared = DocLibrary()

    private let fileManager = FileManager.default

    private var cachedSongs: [DocMediaItem] = []
    private var cachedAlbums: [DocCollection] = []
    private var cachedArtists: [DocCollection] = []
    private var lastScan: Date = .distantPast

    var documentsDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var musicDirectory: URL {
        let primary = documentsDirectory.appendingPathComponent("music", isDirectory: true)
        if fileManager.fileExists(atPath: primary.path) { return primary }
        return documentsDirectory.appendingPathComponent("com.apple.music", isDirectory: true)
    }

    var photosDirectory: URL {
        let primary = documentsDirectory.appendingPathComponent("photos", isDirectory: true)
        if fileManager.fileExists(atPath: primary.path) { return primary }
        return documentsDirectory.appendingPathComponent("com.apple.photos", isDirectory: true)
    }

    static let audioExtensions: [String] = ["wav", "mp3", "m4a", "aac", "aif", "aiff", "caf", "alac"]
    static let imageExtensions: [String] = ["jpeg", "jpg", "png"]

    private func stableID(_ string: String) -> UInt64 {
        var hash: UInt64 = 1469598103934665603
        for scalar in string.unicodeScalars {
            hash ^= UInt64(scalar.value)
            hash = hash.multipliedReportingOverflow(by: 1099511628211).partialValue
        }
        return hash & 0x7FFF_FFFF_FFFF_FFFF
    }

    private func files(in directory: URL) -> [URL] {
        guard let list = try? fileManager.contentsOfDirectory(at: directory,
                                                             includingPropertiesForKeys: [.isRegularFileKey],
                                                             options: [.skipsHiddenFiles]) else { return [] }
        return list.filter { url in
            let name = url.lastPathComponent
            return !name.hasPrefix(".") && (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
        }
    }

    /// Splits "Title-Album.ext" into a track title and album name.
    private func splitName(_ base: String) -> (title: String, album: String) {
        guard let dash = base.lastIndex(of: "-") else { return (base, "Music") }
        let title = String(base[base.startIndex..<dash])
        let album = String(base[base.index(after: dash)...])
        if title.isEmpty || album.isEmpty { return (base, "Music") }
        return (title, album)
    }

    private func coverURL(forAlbum album: String, in directory: URL, allFiles: [URL]) -> URL? {
        let images = allFiles.filter { Self.imageExtensions.contains($0.pathExtension.lowercased()) }
        // "<Album>-<Artist>.jpg" first, then "<Album>.jpg", then anything starting with "<Album>-"
        if let exact = images.first(where: { $0.deletingPathExtension().lastPathComponent == album }) { return exact }
        if let prefixed = images.first(where: { $0.deletingPathExtension().lastPathComponent.hasPrefix(album + "-") }) { return prefixed }
        return nil
    }

    private func artistName(album: String, in directory: URL, allFiles: [URL]) -> String {
        let images = allFiles.filter { Self.imageExtensions.contains($0.pathExtension.lowercased()) }
        for image in images {
            let base = image.deletingPathExtension().lastPathComponent
            if base.hasPrefix(album + "-") {
                return String(base.dropFirst(album.count + 1))
            }
        }
        return "未知艺人"
    }

    private var scanStamp: Date? {
        let directory = musicDirectory
        let attributes = try? fileManager.attributesOfItem(atPath: directory.path)
        let modified = attributes?[.modificationDate] as? Date
        return modified
    }

    func reloadIfNeeded() {
        let stamp = scanStamp
        if stamp == nil { return }
        if stamp == lastScan, !cachedSongs.isEmpty { return }
        lastScan = stamp ?? Date()
        scan()
    }

    func scan() {
        let directory = musicDirectory
        let all = files(in: directory)
        let audio = all.filter { Self.audioExtensions.contains($0.pathExtension.lowercased()) }

        var songs: [DocMediaItem] = []
        var albumMap: [String: [DocMediaItem]] = [:]

        for url in audio {
            let base = url.deletingPathExtension().lastPathComponent
            let (title, album) = splitName(base)
            let albumID = stableID(album)
            let artist = artistName(album: album, in: directory, allFiles: all)
            let artworkImage: UIImage? = coverURL(forAlbum: album, in: directory, allFiles: all)
                .flatMap { UIImage(contentsOfFile: $0.path) }
            let artwork = artworkImage == nil ? nil : DocArtwork(artworkImage)
            var duration: TimeInterval = 0
            if let player = try? AVAudioPlayer(contentsOf: url) {
                duration = player.duration
            }
            let item = DocMediaItem(url: url,
                                    title: title,
                                    artist: artist,
                                    albumTitle: album,
                                    albumPersistentID: albumID,
                                    artistPersistentID: stableID(artist),
                                    playbackDuration: duration,
                                    artwork: artwork,
                                    persistentID: stableID(url.path))
            songs.append(item)
            albumMap[album, default: []].append(item)
        }

        songs.sort { ($0.albumTitle ?? "", $0.title ?? "") < ($1.albumTitle ?? "", $1.title ?? "") }
        cachedSongs = songs

        var albums: [DocCollection] = []
        for (album, tracks) in albumMap {
            var sorted = tracks.sorted { ($0.title ?? "") < ($1.title ?? "") }
            if sorted.count > 1, let first = sorted.first {
                sorted.removeAll { $0.persistentID == first.persistentID }
                sorted.insert(first, at: 0)
            }
            albums.append(DocCollection(items: sorted))
        }
        albums.sort { ($0.representativeItem?.albumTitle ?? "") < ($1.representativeItem?.albumTitle ?? "") }
        cachedAlbums = albums

        var artistMap: [String: [DocCollection]] = [:]
        for album in albums {
            let artist = album.representativeItem?.artist ?? "未知艺人"
            artistMap[artist, default: []].append(album)
        }
        var artists: [DocCollection] = []
        for (artist, artistAlbums) in artistMap {
            let flat = artistAlbums.flatMap { $0.items ?? [] }
            var collection = DocCollection(items: flat)
            collection.persistentID = stableID(artist)
            collection.representativeItem = flat.first
            artists.append(collection)
        }
        artists.sort { ($0.representativeItem?.artist ?? "") < ($1.representativeItem?.artist ?? "") }
        cachedArtists = artists
    }

    var songs: [DocMediaItem] {
        reloadIfNeeded()
        return cachedSongs
    }

    var albums: [DocCollection] {
        reloadIfNeeded()
        return cachedAlbums
    }

    var artists: [DocCollection] {
        reloadIfNeeded()
        return cachedArtists
    }

    var playlists: [DocCollection] { [] }

    func songsQuery() -> DocQuery { DocQuery(kind: .songs) }
    func albumsQuery() -> DocQuery { DocQuery(kind: .albums) }
    func artistsQuery() -> DocQuery { DocQuery(kind: .artists) }
    func playlistsQuery() -> DocQuery { DocQuery(kind: .playlists) }

    func filteredSongs(_ predicate: DocPredicate?) -> [DocMediaItem] {
        let all = songs
        guard let predicate, let value = predicate.value else { return all }
        if predicate.property == .albumPersistentID, let album = value as? UInt64 {
            return all.filter { $0.albumPersistentID == album }
        }
        if predicate.property == .artistPersistentID, let artist = value as? UInt64 {
            return all.filter { $0.artistPersistentID == artist }
        }
        return all
    }

    func filteredAlbums(_ predicate: DocPredicate?) -> [DocCollection] {
        let all = albums
        guard let predicate, let value = predicate.value else { return all }
        if predicate.property == .artistPersistentID, let artist = value as? UInt64 {
            return all.filter { $0.representativeItem?.artistPersistentID == artist }
        }
        return all
    }
}

// MARK: - Player

final class DocPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = DocPlayer()

    private var audio: AVAudioPlayer?
    private var queue: [DocMediaItem] = []
    private var queueIndex: Int = 0

    var nowPlayingItem: DocMediaItem?
    var playbackState: DocPlaybackState = .stopped
    var shuffleMode: DocShuffleMode = .off
    var repeatMode: DocRepeatMode = .off

    var currentPlaybackTime: TimeInterval {
        get { audio?.currentTime ?? 0 }
        set {
            guard let audio else { return }
            audio.currentTime = min(max(0, newValue), audio.duration)
        }
    }

    func setQueue(with collection: DocCollection) {
        queue = collection.items ?? []
        queueIndex = 0
        if let first = queue.first {
            nowPlayingItem = first
            notifyItemChanged()
        }
    }

    func prepareToPlay(_ completion: @escaping (Error?) -> Void) {
        completion(nil)
    }

    func play() {
        if audio == nil, let item = nowPlayingItem {
            load(item)
        }
        guard let audio else { return }
        if !audio.isPlaying {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
                try AVAudioSession.sharedInstance().setActive(true)
            } catch {
                // keep going; playback may still work
            }
            audio.play()
            playbackState = .playing
            notifyStateChanged()
        }
    }

    func pause() {
        audio?.pause()
        playbackState = .paused
        notifyStateChanged()
    }

    func skipToNextItem() {
        guard !queue.isEmpty else { return }
        if shuffleMode == .songs {
            queueIndex = Int.random(in: 0..<queue.count)
        } else {
            queueIndex += 1
            if queueIndex >= queue.count {
                if repeatMode == .all { queueIndex = 0 } else { queueIndex = queue.count - 1; return }
            }
        }
        nowPlayingItem = queue[queueIndex]
        load(nowPlayingItem)
        play()
        notifyItemChanged()
    }

    func skipToPreviousItem() {
        guard !queue.isEmpty else { return }
        if currentPlaybackTime > 3 {
            currentPlaybackTime = 0
            return
        }
        queueIndex = max(0, queueIndex - 1)
        nowPlayingItem = queue[queueIndex]
        load(nowPlayingItem)
        play()
        notifyItemChanged()
    }

    func skipToBeginning() {
        currentPlaybackTime = 0
    }

    private func load(_ item: DocMediaItem?) {
        audio?.stop()
        audio = nil
        guard let item, let player = try? AVAudioPlayer(contentsOf: item.url) else { return }
        player.delegate = self
        player.prepareToPlay()
        audio = player
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if repeatMode == .one {
            player.currentTime = 0
            player.play()
            return
        }
        skipToNextItem()
    }

    private func notifyItemChanged() {
        NotificationCenter.default.post(name: .docNowPlayingItemDidChange, object: nil)
    }

    private func notifyStateChanged() {
        NotificationCenter.default.post(name: .docPlaybackStateDidChange, object: nil)
    }
}

extension Notification.Name {
    static let docNowPlayingItemDidChange = Notification.Name("DocNowPlayingItemDidChange")
    static let docPlaybackStateDidChange = Notification.Name("DocPlaybackStateDidChange")
}

// MARK: - Photos shim

enum DocMediaType: Int {
    case unknown = 0
    case image = 1
    case video = 2
    case audio = 3
}

struct DocPhoto: Hashable {
    let url: URL
    let mediaType: DocMediaType
    let duration: Double
    let location: CLLocation?
    let creationDate: Date?
    let pixelWidth: Int
    let pixelHeight: Int

    var localIdentifier: String { url.path }

    static let empty = DocPhoto(url: URL(fileURLWithPath: "/dev/null"),
                                mediaType: .unknown,
                                duration: 0,
                                location: nil,
                                creationDate: nil,
                                pixelWidth: 0,
                                pixelHeight: 0)
}

extension DocPhoto {
    func getImageData(_ index: Int, completionHandler: @escaping ((_ index: Int, _ image: UIImage?) -> Void)) {
        let image = UIImage(contentsOfFile: url.path)
        DispatchQueue.main.async {
            completionHandler(index, image)
        }
    }

    func getMainImage(completionHandler: @escaping ((_ image: UIImage?) -> Void)) {
        let image = UIImage(contentsOfFile: url.path)
        DispatchQueue.main.async {
            completionHandler(image)
        }
    }
}

final class DocPhotoLibrary {
    static let shared = DocPhotoLibrary()

    private let fileManager = FileManager.default

    var photosDirectory: URL { DocLibrary.shared.photosDirectory }

    func loadPhotos() -> [DocPhoto] {
        let directory = photosDirectory
        guard let list = try? fileManager.contentsOfDirectory(at: directory,
                                                             includingPropertiesForKeys: [.isRegularFileKey, .creationDateKey],
                                                             options: [.skipsHiddenFiles]) else { return [] }
        var photos: [DocPhoto] = []
        for url in list.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let ext = url.pathExtension.lowercased()
            guard ["jpeg", "jpg", "png", "heic"].contains(ext) else { continue }
            let values = try? url.resourceValues(forKeys: [.creationDateKey])
            var width = 0
            var height = 0
            if let image = UIImage(contentsOfFile: url.path) {
                width = Int(image.size.width)
                height = Int(image.size.height)
            }
            photos.append(DocPhoto(url: url,
                                   mediaType: .image,
                                   duration: 0,
                                   location: nil,
                                   creationDate: values?.creationDate,
                                   pixelWidth: width,
                                   pixelHeight: height))
        }
        return photos
    }
}


func docArtworkImage(_ item: DocMediaItem?, size: CGSize = CGSize(width: 400, height: 400)) -> UIImage {
    item?.artwork?.image(at: size) ?? UIImage(named: "noartplaceholder") ?? UIImage()
}
