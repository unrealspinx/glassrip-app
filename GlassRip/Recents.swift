import Foundation
import Observation
import UIKit

/// A song that was played, saved or not. Kept with its own small cover, because a streamed song's files are discarded.
struct RecentSong: Codable, Identifiable, Hashable {
    var result: SearchResult
    var file: String?
    var cover: String?
    var played = Date.now

    var id: String { result.key }
}

/// The songs played last, newest first, for Home. In Application Support/Recents.
@MainActor
@Observable
final class Recents {
    private(set) var songs: [RecentSong] = []
    private static let limit = 30
    private static var folder: URL { URL.applicationSupportDirectory.appending(path: "Recents", directoryHint: .isDirectory) }
    private static var list: URL { folder.appending(path: "recents.json") }

    init() {
        songs = (try? Data(contentsOf: Self.list)).flatMap { try? JSONDecoder().decode([RecentSong].self, from: $0) } ?? []
    }

    func coverURL(of song: RecentSong) -> URL? { song.cover.map { Self.folder.appending(path: $0) } }

    func note(_ track: Track, in model: AppModel) {
        let result = PlaylistSong(track).found ?? SearchResult(key: "file-" + track.fileName, url: "", title: track.title,
                                                               artists: track.info.artists ?? track.artist.map { [$0] }, album: track.album)
        let old = songs.first { $0.id == result.key }
        var song = RecentSong(result: result, file: track.isSaved ? track.fileName : nil, cover: old?.cover)
        song.cover = copyCover(track) ?? song.cover
        songs.removeAll { $0.id == song.id }
        songs.insert(song, at: 0)
        for gone in songs.dropFirst(Self.limit) { if let cover = coverURL(of: gone) { try? FileManager.default.removeItem(at: cover) } }
        songs = Array(songs.prefix(Self.limit))
        save()
        guard song.cover == nil else { return }
        Task {  // a streamed song's cover may come a little later
            try? await Task.sleep(for: .seconds(12))
            guard let now = model.player.current, now.id == track.id, let cover = copyCover(now),
                  let index = songs.firstIndex(where: { $0.id == song.id }) else { return }
            songs[index].cover = cover
            save()
        }
    }

    func clear() {
        try? FileManager.default.removeItem(at: Self.folder)
        songs = []
    }

    private func copyCover(_ track: Track) -> String? {
        guard let url = track.artworkURL, let image = ArtworkView.read(url, pixels: 640), let data = image.jpegData(compressionQuality: 0.85),
              (try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)) != nil else { return nil }
        let name = Library.incompleteName(track.key ?? track.fileName).prefix(120) + ".jpg"
        return (try? data.write(to: Self.folder.appending(path: String(name)), options: .atomic)) == nil ? nil : String(name)
    }

    private func save() {
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(songs).write(to: Self.list, options: .atomic)
    }
}
