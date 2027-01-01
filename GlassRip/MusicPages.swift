import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit

/// An artist or album page, pushed onto a tab's navigation stack. The IDs are YouTube Music's; without
/// them the computer finds the page by name, and by one of its songs when there is one.
enum MusicPage: Hashable {
    case artist(name: String, id: String?, song: String?)
    case album(title: String, artist: String?, id: String?, song: String?, duration: Double?)
    /// A YouTube Music playlist.
    case playlist(id: String)
    /// Every album or single of an artist.
    case albums(title: String, artist: String, list: [AlbumSummary])
    /// A playlist on this iPhone.
    case saved(Playlist.ID)
    /// A list in the Library.
    case shelf(LibraryShelf)

    var name: String {
        switch self {
        case .artist(let name, _, _): name
        case .album(let title, _, _, _, _): title
        case .playlist: "Playlist"
        case .albums(let title, _, _): title
        case .saved: "Playlist"
        case .shelf(let shelf): shelf.rawValue
        }
    }

    /// The album, EP or single a saved song is on.
    static func albumPage(of track: Track) -> MusicPage? {
        guard let album = track.album, !album.isEmpty else { return nil }
        return .album(title: album, artist: track.info.albumArtist ?? track.info.artists?.first,
                      id: nil, song: track.title, duration: track.info.duration)
    }

    /// One page for each of a saved song's artists.
    static func artistPages(of track: Track) -> [MusicPage] {
        let names = track.info.artists ?? track.artist.map { [$0] } ?? []
        return names.map { .artist(name: $0, id: nil, song: track.title) }
    }

    static func albumPage(of result: SearchResult) -> MusicPage? {
        guard let album = result.album, !album.isEmpty else { return nil }
        return .album(title: album, artist: result.artists?.first, id: result.albumId, song: result.title,
                      duration: result.duration)
    }

    static func artistPages(of result: SearchResult) -> [MusicPage] {
        if let refs = result.artistRefs, !refs.isEmpty {
            return refs.map { .artist(name: $0.name, id: $0.id, song: result.title) }
        }
        return (result.artists ?? []).map { .artist(name: $0, id: nil, song: result.title) }
    }
}

struct PageArtist: Codable, Hashable {
    var name: String
    var id: String?
}

/// GET /artist.
struct ArtistPage: Decodable {
    struct Signature: Decodable, Hashable {
        var url: String
        var aspect: Double?
    }

    var id: String?
    var name: String
    var cover: String?
    var bio: String?
    var signature: Signature?
    /// The artist's name as they draw it, on a clear background.
    var logo: String?
    var songs: [SearchResult]?
    var albums: [AlbumSummary]?
    var singles: [AlbumSummary]?
    var share: String?
}

/// An album, EP or single in an artist's lists.
struct AlbumSummary: Decodable, Hashable, Identifiable {
    var id: String
    var title: String
    var year: String?
    var kind: String?
    var explicit: Bool?
    var artwork: String?
}

/// GET /album.
struct AlbumPage: Decodable {
    var id: String?
    var title: String
    var kind: String?
    var year: String?
    var artists: [PageArtist]?
    var artwork: String?
    var duration: Double?
    var explicit: Bool?
    /// A few sentences about the album, from Wikipedia.
    var about: String?
    var tracks: [SearchResult]?
    /// Songs that can't be played, listed in grey.
    var missing: [MissingSong]?
    var share: String?
    /// "2025-02-14", the label's copyright line, and Apple's own flag for the master, as Apple's catalogue has them.
    var released: String?
    var copyright: String?
    var digitalMaster: Bool?
}

struct MissingSong: Decodable, Hashable {
    var title: String
    var artists: [String]?
    var duration: Double?
    var explicit: Bool?
    var trackNumber: Int?
}

/// A song waiting to play after Play Next or Add to Queue: saved on this iPhone, or prepared by the computer.
enum QueuedSong: Hashable {
    case saved(Track)
    case result(SearchResult)

    var title: String {
        switch self {
        case .saved(let track): track.title
        case .result(let result): result.displayTitle
        }
    }

    var artist: String? {
        switch self {
        case .saved(let track): track.artist
        case .result(let result): result.artistText
        }
    }
}

/// Download All: songs saved one at a time without being played.
struct BulkSave: Equatable {
    var title: String
    var total: Int
    var done = 0
    var failed = 0
}

/// A song on a page: from the computer (`result`), saved on this iPhone (`saved`), or both.
struct PageSong: Identifiable {
    let id: String
    let title: String
    let artists: [String]
    let duration: Double?
    let explicit: Bool
    let number: Int?
    let artwork: String?
    let result: SearchResult?
    let saved: Track?

    var dateAdded: Date? { saved?.info.dateAdded }
    var queued: QueuedSong? {
        if let saved { return QueuedSong.saved(saved) }
        if let result { return QueuedSong.result(result) }
        return nil
    }
}

extension PageSong {
    init(missing song: MissingSong) {
        id = "missing-\(song.trackNumber ?? 0)-\(song.title)"
        title = song.title
        artists = song.artists ?? []
        duration = song.duration
        explicit = song.explicit == true
        number = song.trackNumber
        artwork = nil
        result = nil
        saved = nil
    }

    init(result: SearchResult, saved: Track?) {
        id = result.key
        title = result.displayTitle
        artists = result.artists ?? []
        duration = result.duration ?? saved?.info.duration
        explicit = result.explicit == true
        number = result.trackNumber
        artwork = result.artwork
        self.result = result
        self.saved = saved
    }

    init(saved track: Track) {
        id = track.id
        title = track.title
        artists = track.info.artists ?? track.artist.map { [$0] } ?? []
        duration = track.info.duration
        explicit = track.info.explicit == true
        number = track.info.trackNumber
        artwork = nil
        result = nil
        saved = track
    }
}

/// Comparing names and titles from different sources.
enum Names {
    /// Lower case, without accents or punctuation. A name made only of symbols stays as it is.
    static func plain(_ text: String?) -> String {
        guard let text else { return "" }
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        let words = folded.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return words.isEmpty ? folded.trimmingCharacters(in: .whitespaces) : words.joined(separator: " ")
    }

    /// A title without bracketed parts or featured artists: "luther (with SZA)" is "luther".
    static func baseTitle(_ title: String?) -> String {
        guard let title else { return "" }
        var text = title.replacingOccurrences(of: #"\s*[\(\[][^\)\]]*[\)\]]"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"\s+(feat\.?|ft\.?|featuring)\s.*$"#, with: "",
                                         options: [.regularExpression, .caseInsensitive])
        let base = plain(text)
        return base.isEmpty ? plain(title) : base
    }
}

/// Plays a page's songs from `song` on, in the order shown: through the computer when the page came from
/// it (saved songs still play from the iPhone), otherwise from the library.
@MainActor
func playSongs(_ songs: [PageSong], from song: PageSong, model: AppModel) {
    let songs = songs.filter { $0.queued != nil }  // not the ones listed in grey
    let results = songs.compactMap(\.result)
    if let result = song.result, results.count == songs.count {
        return model.play(result, in: results)
    }
    if let track = song.saved {
        model.play(track, in: songs.compactMap(\.saved))
    } else if let result = song.result {
        model.play(result, in: results)
    }
}

/// Plays `song` from the list in its lossless or Dolby Atmos copy.
@MainActor
func playSongs(_ songs: [PageSong], from song: PageSong, as copy: LosslessPolicy.Copy, model: AppModel) {
    if let result = song.result, model.ask(for: copy, of: result) { playSongs(songs, from: song, model: model) }
}

// MARK: - Images

/// Images for pages, loaded through the computer (or from Wikimedia for signatures) and kept for the session.
@MainActor
enum PageImages {
    private static let cache = NSCache<NSString, UIImage>()

    static func load(_ path: String?, client: ServerClient?) async -> UIImage? {
        guard let path else { return nil }
        if let hit = cache.object(forKey: path as NSString) { return hit }
        guard let image = await fetch(path, client: client) else { return nil }
        cache.setObject(image, forKey: path as NSString)
        return image
    }

    /// A picture from the computer. One that doesn't arrive is asked for twice more, a little later.
    static func fetch(_ path: String, client: ServerClient?) async -> UIImage? {
        guard let client else { return nil }
        for wait in [0, 1.5, 4] {
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return nil }
            if let data = try? await client.data(path: path), let image = UIImage(data: data) { return image }
        }
        Diagnostics.log("artwork didn't load: \(path.prefix(24))")
        return nil
    }

    /// A signature from Wikimedia, only if it has transparency: a scan on paper can't be drawn as ink.
    static func signature(_ address: String) async -> UIImage? {
        guard let url = URL(string: address), url.scheme == "https", url.host() == "upload.wikimedia.org" else { return nil }
        if let hit = cache.object(forKey: address as NSString) { return hit }
        guard let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = UIImage(data: data), let image = inkOnly(decoded) else { return nil }
        cache.setObject(image, forKey: address as NSString)
        return image
    }

    /// The signature's ink in white on a clear background. Some files are scans on paper rather than ink on a
    /// transparent background, so the paper (the most common lightness) becomes clear as well as any transparency.
    static func inkOnly(_ image: UIImage) -> UIImage? {
        guard let source = image.cgImage, source.width > 0, source.height > 0, source.width * source.height <= 4_000_000 else { return nil }
        let width = source.width, height = source.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: info) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        // Lightness of each visible pixel (un-premultiplied), to find the paper's and the ink's.
        var lightness = [Double](repeating: 255, count: width * height)
        var visible: [Double] = []
        for index in 0..<(width * height) {
            let alpha = Double(pixels[index * 4 + 3])
            guard alpha > 0 else { continue }
            let red = Double(pixels[index * 4]), green = Double(pixels[index * 4 + 1]), blue = Double(pixels[index * 4 + 2])
            let light = (0.2126 * red + 0.7152 * green + 0.0722 * blue) * 255 / alpha
            lightness[index] = light
            if alpha > 128 { visible.append(light) }
        }
        guard !visible.isEmpty else { return nil }
        visible.sort()
        let opaqueShare = Double(visible.count) / Double(width * height)
        // Mostly transparent: ink on a clear background already, so every visible pixel is ink.
        let paper = opaqueShare < 0.5 ? 256 : visible[visible.count / 2] - 12
        let ink = visible[visible.count / 100]
        let range = max(paper - ink, 40)
        for index in 0..<(width * height) {
            let alpha = Double(pixels[index * 4 + 3])
            let share = min(1, max(0, (paper - lightness[index]) / range))
            let value = UInt8((alpha * share).rounded())
            pixels[index * 4] = value  // white, premultiplied
            pixels[index * 4 + 1] = value
            pixels[index * 4 + 2] = value
            pixels[index * 4 + 3] = value
        }
        guard let output = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space, bitmapInfo: info)?.makeImage() else { return nil }
        return UIImage(cgImage: output, scale: image.scale, orientation: image.imageOrientation)
    }

    /// An artist's logo. One drawn in dark ink becomes white, or it would vanish on the page.
    static func logo(_ path: String?, client: ServerClient?) async -> UIImage? {
        guard let image = await load(path, client: client), let source = image.cgImage else { return nil }
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
        var light = 0.0, ink = 0.0
        for index in 0..<(side * side) {
            let at = index * 4
            light += 0.2126 * Double(pixels[at]) + 0.7152 * Double(pixels[at + 1]) + 0.0722 * Double(pixels[at + 2])
            ink += Double(pixels[at + 3])
        }
        guard ink > 0, ink < Double(side * side) * 255 * 0.9 else { return nil }  // no clear background: not a logo
        let tight = trimmed(image)
        return light / ink < 0.4 ? tight.withTintColor(.white, renderingMode: .alwaysOriginal) : tight
    }

    /// The picture without the empty room around it, so a logo starts where the text below it does.
    private static func trimmed(_ image: UIImage) -> UIImage {
        guard let source = image.cgImage else { return image }
        let width = source.width, height = source.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return image }
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height {
            for x in 0..<width where pixels[(y * width + x) * 4 + 3] > 24 {
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
            }
        }
        guard right >= left, bottom >= top,
              let part = source.cropping(to: CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1))
        else { return image }
        return UIImage(cgImage: part, scale: image.scale, orientation: image.imageOrientation)
    }

    static func local(_ url: URL?) -> UIImage? {
        url.flatMap { UIImage(contentsOfFile: $0.path(percentEncoded: false)) }
    }
}

/// Album covers that move, kept in Caches so an album opens with its animation the next time.
enum AlbumMotionCache {
    static func url(album: String, artist: String) -> URL? {
        let name = "\(album)\u{0}\(artist)".lowercased().utf8.map { String(format: "%02x", $0) }.joined()
        let folder = URL.cachesDirectory.appending(path: "AlbumMotion", directoryHint: .isDirectory)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return nil }
        return folder.appending(path: String(name.prefix(200)) + ".mp4")
    }
}

/// The cover of an album's clean edition, for the flow below an explicit one: its parental advisory label would
/// turn into stripes. Kept in Caches.
enum CleanCover {
    static func find(like cover: UIImage, album: String, artist: String, client: ServerClient?) async -> UIImage? {
        guard let file = AlbumMotionCache.url(album: album, artist: artist)?.deletingPathExtension().appendingPathExtension("clean.jpg") else { return nil }
        var data = try? Data(contentsOf: file)
        if data == nil, let client {
            data = await client.cleanCover(album: album, artist: artist)
            try? data?.write(to: file, options: .atomic)
        }
        guard let image = data.flatMap({ UIImage(data: $0) }), let one = small(cover), let other = small(image) else { return nil }
        // The same picture except for a label: some clean editions have other art.
        var different = 0
        for at in stride(from: 0, to: one.count, by: 4)
        where (0..<3).contains(where: { abs(Int(one[at + $0]) - Int(other[at + $0])) > 36 }) { different += 1 }
        return Double(different) < Double(one.count / 4) * 0.12 ? image : nil
    }

    private static func small(_ image: UIImage) -> [UInt8]? {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let source = image.cgImage,
              let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .medium
        context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
        return pixels
    }
}

/// The colour behind a page: the average of the bottom of its cover, dark enough for white text.
enum PageTint {
    static let fallback = Color(white: 0.11)

    static func color(of image: UIImage?) -> Color {
        guard let image, let input = CIImage(image: image), !input.extent.isEmpty, !input.extent.isInfinite else {
            return fallback
        }
        let extent = input.extent
        let filter = CIFilter.areaAverage()
        filter.inputImage = input
        filter.extent = CGRect(x: extent.minX, y: extent.minY, width: extent.width, height: extent.height * 0.2)
        guard let output = filter.outputImage else { return fallback }
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext(options: [.workingColorSpace: NSNull()])
            .render(output, toBitmap: &pixel, rowBytes: 4,
                    bounds: CGRect(x: output.extent.minX, y: output.extent.minY, width: 1, height: 1),
                    format: .RGBA8, colorSpace: nil)
        var red = Double(pixel[0]) / 255
        var green = Double(pixel[1]) / 255
        var blue = Double(pixel[2]) / 255
        // An average of many colours is muddy; Apple Music's page colour is vivid, so bring the colour back.
        var hue: CGFloat = 0, saturation: CGFloat = 0, bright: CGFloat = 0, alpha: CGFloat = 0
        UIColor(red: red, green: green, blue: blue, alpha: 1).getHue(&hue, saturation: &saturation, brightness: &bright, alpha: &alpha)
        if saturation > 0.08 {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
            UIColor(hue: hue, saturation: min(1, saturation * 1.5), brightness: bright, alpha: 1).getRed(&r, green: &g, blue: &b, alpha: &alpha)
            (red, green, blue) = (Double(r), Double(g), Double(b))
        }
        let light = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        if light > 0.28 {  // white text on it keeps well above 4.5:1
            let scale = 0.28 / light
            red *= scale
            green *= scale
            blue *= scale
        }
        return Color(red: red, green: green, blue: blue)
    }
}

// MARK: - Shared views

/// A cover across the top of a page, fading into the page's colour.
struct PageCover: View {
    let image: UIImage?
    let tint: Color

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(colors: [tint.opacity(0.6), tint], startPoint: .top, endPoint: .bottom)
                }
            }
            .clipped()
            .mask {
                LinearGradient(stops: [.init(color: .black, location: 0.55), .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .accessibilityHidden(true)
    }
}

/// Play, and the shuffle beside it.
struct PageActions: View {
    let enabled: Bool
    /// The round button after Play: Download All on an album. Hidden when nil.
    var plus: (() -> Void)?
    var plusEnabled = true
    /// The round button's symbol and spoken name.
    var plusSymbol = "plus"
    var plusLabel = "Download All"
    let play: (_ shuffled: Bool) -> Void

    var body: some View {
        // Exactly 44 points high: the glass button styles add their own padding and came out much bigger.
        HStack(spacing: 12) {
            round("shuffle", "Shuffle") { play(true) }
            Button { play(false) } label: {
                Label("Play", systemImage: "play.fill")
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)  // the button keeps its size at the largest text sizes
                    .foregroundStyle(.paper)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .frame(width: 116, height: 44)
                    .background(.ink, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            if let plus {
                round(plusSymbol, plusLabel, action: plus)
                    .disabled(!plusEnabled)
            }
        }
        .opacity(enabled ? 1 : 0.5)
        .disabled(!enabled)
    }

    private func round(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.body.weight(.semibold))
                .foregroundStyle(.ink)
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.interactive(), in: .circle)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// A song on an album or artist page: its number or artwork, title, artists and length, and a menu.
struct PageSongRow<More: View>: View {
    let song: PageSong
    let showArtwork: Bool
    let client: ServerClient?
    let isCurrent: Bool
    let isPlaying: Bool
    var allowAlbumLink = true
    /// On an album: the album's artists, left out under each title, and no lengths, as in Apple Music.
    var albumArtists: [String]? = nil
    /// A playlist's song is being found or downloaded right now.
    var isWorking = false
    /// What tapping a song does that can't be played: a playlist lets the user look for it.
    var find: (() -> Void)?
    let tap: () -> Void
    let playNext: () -> Void
    let addToQueue: () -> Void
    /// Plays the song in its lossless or Dolby Atmos copy. Nil without a computer to ask.
    var playCopy: ((LosslessPolicy.Copy) -> Void)?
    /// More for the song's menu.
    @ViewBuilder var more: () -> More
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.openPage) private var openPage

    private var playable: Bool { song.queued != nil }

    private var albumPage: MusicPage? {
        guard allowAlbumLink else { return nil }
        if let result = song.result { return MusicPage.albumPage(of: result) }
        if let saved = song.saved { return MusicPage.albumPage(of: saved) }
        return nil
    }

    private var artistPages: [MusicPage] {
        if let result = song.result { return MusicPage.artistPages(of: result) }
        if let saved = song.saved { return MusicPage.artistPages(of: saved) }
        return []
    }

    var body: some View {
        HStack(spacing: 12) {
            Button { playable ? tap() : find?() } label: {
                HStack(spacing: 12) {
                    leading
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(song.title)
                                .font(.body)
                                .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                                .rowLineLimit(1)
                            if song.explicit {
                                Image(systemName: "e.square.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("Explicit")
                            }
                        }
                        if !song.artists.isEmpty, !sameArtists {
                            Text(song.artists.joined(separator: ", "))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .rowLineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    if isWorking {
                        ProgressView().controlSize(.small).tint(.ink).accessibilityLabel("Downloading")
                    } else if song.saved?.isSaved == true {  // not for a song that is only streaming
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Saved on iPhone")
                    }
                    if albumArtists == nil, !textSize.isAccessibilitySize, let duration = song.duration, duration > 0 {
                        Text(PlaybackScrubber.format(duration))
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!playable && find == nil)
            .accessibilityHint(!playable ? (find == nil ? "Not available to play" : "Not found. Searches for it") : isCurrent ? (isPlaying ? "Pauses" : "Resumes") : "Plays this song")
            .accessibilityAddTraits(isCurrent ? .isSelected : [])

            if playable || find != nil { menu }
        }
        .opacity(playable ? 1 : 0.4)
        .padding(.horizontal)
        .frame(minHeight: 56)
    }

    private var menu: some View {
        Menu {
            if playable {
                Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward", action: playNext)
                Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward", action: addToQueue)
            }
            more()
            GoToButtons(album: albumPage, artists: artistPages) { openPage($0) }
            if let saved = song.saved {
                ShareLink(item: saved.audioURL)
            }
            if let playCopy, song.result != nil, song.saved?.isSaved != true { CopyButtons(play: playCopy) }
        } label: {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .foregroundStyle(.secondary)
        .accessibilityLabel("More for \(song.title)")
    }

    private var sameArtists: Bool {
        guard let albumArtists else { return false }
        let album = Set(albumArtists.map { Names.plain($0) })
        return !album.isEmpty && Set(song.artists.map { Names.plain($0) }).isSubset(of: album)
    }

    @ViewBuilder
    private var leading: some View {
        if showArtwork {
            if let saved = song.saved {
                ArtworkView(url: saved.artworkURL, size: 48, cornerRadius: 6)
            } else {
                RemoteArtwork(path: song.artwork, client: client, size: 48, cornerRadius: 6)
            }
        } else {
            Group {
                if isCurrent {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.fill")
                        .foregroundStyle(Color.accentColor)
                } else {
                    Text(song.number.map { String($0) } ?? "")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.body.monospacedDigit())
            .lineLimit(1)
            .minimumScaleFactor(0.5)  // "12" still fits at the largest text sizes
            .frame(width: 28)
            .accessibilityHidden(true)
        }
    }
}

/// A cover with a title and a line under it: 160 points wide in a row that scrolls, or as wide as its column in a grid.
struct AlbumTile: View {
    let title: String
    let subtitle: String?
    let path: String?
    let localArtwork: URL?
    let client: ServerClient?
    var size: CGFloat? = 160
    /// Shows the picture on this iPhone although there is one on the computer too.
    var prefersLocal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let size {
                cover(size)
            } else {
                Color.clear
                    .aspectRatio(1, contentMode: .fit)
                    .overlay { GeometryReader { cover($0.size.width) } }
            }
            Text(title)
                .font(.subheadline)
                .rowLineLimit(1)
            if let subtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .rowLineLimit(1)
            }
        }
        .frame(width: size, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func cover(_ side: CGFloat) -> some View {
        if localArtwork != nil, path == nil || prefersLocal {
            ArtworkView(url: localArtwork, size: side, cornerRadius: 10)
        } else {
            RemoteArtwork(path: path, client: client, size: side, cornerRadius: 10)
        }
    }
}

/// "Go to Album" and "Go to Artist" for a song's menu; several artists get a submenu.
struct GoToButtons: View {
    let album: MusicPage?
    let artists: [MusicPage]
    let open: (MusicPage) -> Void

    var body: some View {
        if let album {
            Button("Go to Album", systemImage: "square.stack") { open(album) }
        }
        if artists.count == 1, let artist = artists.first {
            Button("Go to Artist", systemImage: "music.microphone") { open(artist) }
        } else if artists.count > 1 {
            Menu("Go to Artist", systemImage: "music.microphone") {
                ForEach(artists, id: \.self) { artist in
                    Button(artist.name) { open(artist) }
                }
            }
        }
    }
}

/// Opens an artist or album page on the tab being used. Set once in ContentView.
struct OpenPage {
    var run: (MusicPage) -> Void = { _ in }
    func callAsFunction(_ page: MusicPage) { run(page) }
}

private struct OpenPageKey: EnvironmentKey {
    static let defaultValue = OpenPage()
}

extension EnvironmentValues {
    var openPage: OpenPage {
        get { self[OpenPageKey.self] }
        set { self[OpenPageKey.self] = newValue }
    }
}

/// The page for a `MusicPage` value.
struct MusicPageView: View {
    let model: AppModel
    let page: MusicPage

    var body: some View {
        switch page {
        case .artist(let name, let id, let song):
            ArtistView(model: model, name: name, id: id, song: song)
        case .album(let title, let artist, let id, let song, let duration):
            AlbumView(model: model, title: title, artist: artist, id: id, song: song, duration: duration)
        case .playlist(let id):
            AlbumView(model: model, title: "Playlist", artist: nil, id: id, song: nil, duration: nil, isPlaylistLink: true)
        case .albums(let title, let artist, let list):
            AlbumListView(model: model, title: title, artist: artist, list: list)
        case .saved(let id):
            PlaylistView(model: model, id: id)
        case .shelf(let shelf):
            LibraryShelfView(model: model, shelf: shelf)
        }
    }
}

/// Every album, or every single, of an artist.
struct AlbumListView: View {
    let model: AppModel
    let title: String
    let artist: String
    let list: [AlbumSummary]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 14, alignment: .top)], spacing: 18) {
                ForEach(list) { album in
                    NavigationLink(value: MusicPage.album(title: album.title, artist: artist, id: album.id, song: nil, duration: nil)) {
                        AlbumTile(title: album.title, subtitle: [album.kind, album.year].compactMap { $0 }.joined(separator: " · "),
                                  path: album.artwork, localArtwork: nil, client: model.client)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.bottom, 30)
        }
        .background(Color.black.ignoresSafeArea())
        .environment(\.colorScheme, .dark)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }
}

/// Shown under a page's buttons when it couldn't come from the computer.
struct PageNotice: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "wifi.slash")
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
    }
}
