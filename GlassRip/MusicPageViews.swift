import SwiftUI
import UIKit

extension AppModel {
    /// Saved songs by an artist, for an artist page that can't come from the computer.
    func savedSongs(by artist: String) -> [Track] {
        let name = Names.plain(artist)
        return tracks.filter { track in
            (track.info.artists ?? track.artist.map { [$0] } ?? []).contains { Names.plain($0) == name }
                || Names.plain(track.info.albumArtist) == name
        }
    }

    /// Saved songs on an album, in album order.
    func savedSongs(onAlbum title: String, artist: String?) -> [Track] {
        let album = Names.plain(title)
        let by = artist.map { Names.plain($0) }
        return tracks
            .filter { track in
                guard Names.plain(track.album) == album else { return false }
                guard let by, !by.isEmpty else { return true }
                let names = (track.info.artists ?? track.artist.map { [$0] } ?? []) + [track.info.albumArtist ?? ""]
                return names.contains { Names.plain($0) == by }
            }
            .sorted { ($0.info.discNumber ?? 1, $0.info.trackNumber ?? 999) < ($1.info.discNumber ?? 1, $1.info.trackNumber ?? 999) }
    }

    func isCurrent(_ song: PageSong) -> Bool {
        guard let current = player.current else { return false }
        return current.id == song.saved?.id || (current.key != nil && current.key == song.result?.key)
    }
}

/// A message from the app over a page, such as "Added to the queue".
struct PageToast: View {
    let model: AppModel

    var body: some View {
        if let notice = model.notice {
            NoticeView(notice: notice)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassEffect(.regular, in: .rect(cornerRadius: 18))
                .padding(.horizontal)
                .task(id: notice) {
                    guard notice.kind == .success else { return }
                    try? await Task.sleep(for: .seconds(3))
                    if model.notice == notice { model.showNotice(nil) }
                }
        }
    }
}

// MARK: - Artist

struct ArtistView: View {
    let model: AppModel
    let name: String
    let id: String?
    let song: String?

    @State private var page: ArtistPage?
    @State private var problem: Notice?
    @State private var loading = true
    @State private var cover: UIImage?
    @State private var tint = PageTint.fallback
    @State private var signature: UIImage?
    @State private var art: MeltingStill?
    @State private var logo: UIImage?
    @State private var bioOpen = false

    private var displayName: String { page?.name ?? name }
    private var saved: [Track] { model.savedSongs(by: name) }

    private var songs: [PageSong] {
        if let results = page?.songs, !results.isEmpty {
            return results.map { PageSong(result: $0, saved: model.savedTrack(for: $0)) }
        }
        return saved.map { PageSong(saved: $0) }
    }

    private struct LocalAlbum: Identifiable {
        let title: String
        let track: Track
        var id: String { title }
    }

    /// The albums of saved songs, one tile each.
    private var localAlbums: [LocalAlbum] {
        var seen = Set<String>()
        return saved.compactMap { track in
            guard let album = track.album, seen.insert(Names.plain(album)).inserted else { return nil }
            return LocalAlbum(title: album, track: track)
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()  // no tint from the photo: it turned muddy brown on many
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    header
                    sections
                }
                .padding(.bottom, 30)
            }
            .contentMargins(.top, UserDefaults.standard.bool(forKey: "previewPulled") ? 220 : 0, for: .scrollContent)
            .ignoresSafeArea(edges: .top)
            .scrollEdgeEffectHidden(true, for: .top)  // no blurred bar over the photo
        }
        .environment(\.colorScheme, .dark)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbarColorScheme(.dark, for: .navigationBar)
        .safeAreaInset(edge: .bottom) { PageToast(model: model) }
        .task { await load() }
        .task(id: page?.cover) { await loadCover() }
        .task(id: cover) { if let cover { art = await MeltingStill.make(cover) } }
        .task(id: page?.logo) { logo = await PageImages.logo(page?.logo, client: model.client) }
        .task(id: page?.signature?.url) {
            guard let address = page?.signature?.url else { return }
            signature = await PageImages.signature(address)
        }
    }

    private var sections: some View {
        VStack(alignment: .leading, spacing: 22) {
            if let problem, page == nil { PageNotice(message: problem.message) }
            if let bio = page?.bio, !bio.isEmpty { about(bio) }
            if let signature, let page { signatureView(signature, page: page) }
            topSongs
            shelf("Albums", page?.albums)
            shelf("Singles & EPs", page?.singles)
            if page == nil, !loading, !localAlbums.isEmpty { offlineAlbums }
        }
    }

    private var header: some View {
        ZStack(alignment: .bottom) {
            PageCover(image: cover, tint: tint)
                .overlay(alignment: .top) {  // pulled down, the photo's colours go on up
                    if let art {
                        GeometryReader { geometry in
                            MeltingAbove(still: art, width: geometry.size.width, edge: art.rim * geometry.size.width)
                        }
                    }
                }
            VStack(alignment: .leading, spacing: 14) {
                // The name as the artist draws it, or in plain letters.
                Group {
                    if let logo {
                        Image(uiImage: logo)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 280, maxHeight: 110, alignment: .bottomLeading)
                            .shadow(color: .black.opacity(0.45), radius: 10)
                            .accessibilityLabel(displayName)
                    } else {
                        Text(displayName)
                            .font(.largeTitle.bold())
                            .foregroundStyle(.ink)
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                    }
                }
                .accessibilityAddTraits(.isHeader)
                PageActions(enabled: !songs.isEmpty, play: { shuffled in
                    let list = shuffled ? songs.shuffled() : songs
                    if let first = list.first { playSongs(list, from: first, model: model) }
                })
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
        }
    }

    private func about(_ bio: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("About the artist")
                .font(.title3.bold())
                .foregroundStyle(.ink)
            Text(bio)
                .font(.body)
                .foregroundStyle(.ink.opacity(0.85))
                .lineLimit(bioOpen ? nil : 3)
            if bio.count > 140 {
                Button(bioOpen ? "Less" : "More") { withAnimation(.smooth) { bioOpen.toggle() } }
                    .font(.body.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
            }
        }
        .padding(.horizontal)
    }

    private func signatureView(_ image: UIImage, page: ArtistPage) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(uiImage: image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .foregroundStyle(.ink)
                .frame(height: 64)
                .accessibilityHidden(true)
            Text("Signed by \(page.name)")
                .font(.footnote)
                .foregroundStyle(.ink.opacity(0.6))
        }
        .padding(.horizontal)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var topSongs: some View {
        if !songs.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text(page?.songs?.isEmpty == false ? "Top Songs" : "On This iPhone")
                    .font(.title3.bold())
                    .foregroundStyle(.ink)
                    .padding(.horizontal)
                // Five at a time, swiped sideways; the next ones show at the edge.
                let columns = stride(from: 0, to: songs.count, by: 5).map { Array(songs[$0..<min($0 + 5, songs.count)]) }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: 0) {
                        ForEach(columns, id: \.first?.id) { column in
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(column) { topSong($0) }
                            }
                            .containerRelativeFrame(.horizontal) { width, _ in columns.count > 1 ? width - 28 : width }
                        }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned)
                .scrollDisabled(columns.count < 2)
            }
        }
    }

    private func topSong(_ song: PageSong) -> some View {
        PageSongRow(song: song, showArtwork: true, client: model.client, isCurrent: model.isCurrent(song),
                    isPlaying: model.player.isPlaying) {
            if model.isCurrent(song) { model.player.togglePlayPause() } else { playSongs(songs, from: song, model: model) }
        } playNext: {
            if let queued = song.queued { model.enqueue(queued, next: true) }
        } addToQueue: {
            if let queued = song.queued { model.enqueue(queued, next: false) }
        } playCopy: { copy in
            playSongs(songs, from: song, as: copy, model: model)
        } more: {
            if let new = PlaylistSong(song) { AddToPlaylistMenu(model: model, songs: [new]) }
        }
    }

    @ViewBuilder
    private func shelf(_ title: String, _ albums: [AlbumSummary]?) -> some View {
        if let albums, !albums.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                NavigationLink(value: MusicPage.albums(title: title, artist: displayName, list: albums)) {
                    HStack(spacing: 5) {
                        Text(title)
                            .font(.title3.bold())
                            .foregroundStyle(.ink)
                        Image(systemName: "chevron.right")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.ink.opacity(0.5))
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows all of them")
                .padding(.horizontal)
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(albums) { album in
                            NavigationLink(value: MusicPage.album(title: album.title, artist: displayName, id: album.id, song: nil, duration: nil)) {
                                AlbumTile(title: album.title, subtitle: [album.kind, album.year].compactMap { $0 }.joined(separator: " · "),
                                          path: album.artwork, localArtwork: nil, client: model.client)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    /// Albums of saved songs, when the page itself couldn't be loaded.
    private var offlineAlbums: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Albums")
                .font(.title3.bold())
                .foregroundStyle(.ink)
                .padding(.horizontal)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(localAlbums) { item in
                        NavigationLink(value: MusicPage.album(title: item.title, artist: name, id: nil, song: nil, duration: nil)) {
                            AlbumTile(title: item.title, subtitle: nil, path: nil, localArtwork: item.track.artworkURL, client: nil)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal)
            }
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        if let local = saved.first { cover = PageImages.local(local.artworkURL); tint = PageTint.color(of: cover) }
        do {
            page = try await model.reach { try await $0.artist(name: name, id: id, song: song) }.answer
            problem = nil
        } catch {
            problem = ServerClient.describe(error)
        }
    }

    private func loadCover() async {
        guard let path = page?.cover, let image = await PageImages.load(path, client: model.client) else { return }
        cover = image
        tint = PageTint.color(of: image)
    }
}

// MARK: - Album

private enum AlbumSort: String, CaseIterable, Identifiable {
    case dateAdded = "Date Added", standard = "Default Order", az = "Alphabetical (A to Z)", za = "Alphabetical (Z to A)"
    var id: String { rawValue }
}

struct AlbumView: View {
    let model: AppModel
    let title: String
    let artist: String?
    let id: String?
    let song: String?
    let duration: Double?
    /// `id` is a YouTube Music playlist's. An album's own playlist link opens the album.
    var isPlaylistLink = false

    @Environment(\.openPage) private var openPage
    @State private var page: AlbumPage?
    @State private var problem: Notice?
    @State private var loading = true
    @State private var art: MeltingStill?
    @State private var sort = AlbumSort.standard
    @State private var search = ""
    @State private var searching = false
    @State private var aboutOpen = false
    @State private var badgeInfo: BadgeInfo?
    /// The album's animated cover from Apple Music, once it is on the phone.
    @State private var motion: URL?
    /// Its first frame, which the page continues below it.
    @State private var motionStill: MeltingStill?
    /// The end of the description's second line, where MORE goes.
    @ScaledMetric(relativeTo: .subheadline) private var aboutLine: CGFloat = 20
    @ScaledMetric(relativeTo: .footnote) private var moreWidth: CGFloat = 44
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Songs from many albums and artists: each with its own cover and artist.
    private var isPlaylist: Bool { isPlaylistLink && (page?.kind ?? "Playlist") == "Playlist" }

    private var songs: [PageSong] {
        let results = page?.tracks ?? [], missing = page?.missing ?? []
        if !results.isEmpty || !missing.isEmpty {
            let found = results.map { PageSong(result: $0, saved: model.savedTrack(for: $0)) }
            guard !missing.isEmpty else { return found }
            return (found + missing.map { PageSong(missing: $0) }).sorted { ($0.number ?? 999) < ($1.number ?? 999) }
        }
        if isPlaylistLink { return [] }
        return model.savedSongs(onAlbum: title, artist: artist).map { PageSong(saved: $0) }
    }

    private func arranged(_ songs: [PageSong]) -> [PageSong] {
        var list = songs
        let text = search.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty {
            list = list.filter { ([$0.title] + $0.artists).contains { $0.localizedStandardContains(text) } }
        }
        switch sort {
        case .standard: return list
        case .az: return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .za: return list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedDescending }
        case .dateAdded:  // newest first; songs that aren't on the iPhone follow in album order
            let have = list.filter { $0.dateAdded != nil }.sorted { ($0.dateAdded ?? .distantPast) > ($1.dateAdded ?? .distantPast) }
            return have + list.filter { $0.dateAdded == nil }
        }
    }

    private var artists: [PageArtist] {
        if let found = page?.artists, !found.isEmpty { return found }
        return artist.map { [PageArtist(name: $0, id: nil)] } ?? []
    }

    var body: some View {
        let all = songs
        let shown = arranged(all)
        CoverPage(model: model, still: still, motion: motion, prompt: isPlaylist ? "Search this playlist" : "Search this album",
                  search: $search, searching: $searching) {
            header(shown)
            if let problem, page == nil { PageNotice(message: problem.message) }
            bulkStatus
            list(shown)
            footer(all)
        }
        .toolbar { toolbarItems(shown) }
        .task { await load() }
        .task(id: page?.artwork) {
            guard let image = await PageImages.load(page?.artwork, client: model.client) else { return }
            show(image)
            guard page?.explicit == true, let artist = artists.first?.name,
                  let clean = await CleanCover.find(like: image, album: page?.title ?? title, artist: artist, client: model.client) else { return }
            art = MeltingStill(image, clean: clean)
        }
        .task(id: page?.title) { await loadMotion() }
        .badgeCard($badgeInfo)
    }

    // MARK: Parts

    /// The cover from edge to edge, 1:1, or the animated one, 1:1.1, flows down behind the songs.
    private var still: MeltingStill? { motion == nil ? art : (motionStill ?? art) }

    /// As in Apple Music: the cover fills the top, then the title and artist centered over its fade, Play and
    /// Shuffle, and the description.
    private func header(_ shown: [PageSong]) -> some View {
        VStack(spacing: 0) {
            Color.clear.aspectRatio(motion == nil ? 1 : 1 / MeltingArt.canvas, contentMode: .fit)  // the art lies behind the page
                .padding(.top, motion == nil ? MeltingArt.statusBar : 0)
            VStack(spacing: 2) {
                titleText
                    .font(.title2.bold())
                    .foregroundStyle(.ink)
                    .multilineTextAlignment(.center)
                    .accessibilityAddTraits(.isHeader)
                artistLine
                detailsLine
                PageActions(enabled: shown.contains { $0.queued != nil },
                            plus: saveAction,
                            plusEnabled: model.bulk == nil,
                            plusSymbol: "arrow.down") { shuffled in play(shown, shuffled: shuffled) }
                    .padding(.top, 12)
                if let about = page?.about, !about.isEmpty { aboutText(about) }
                Divider().overlay(.ink.opacity(0.25)).padding(.top, 14)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 20)
            .padding(.top, 12)  // below the cover: nothing lies over it
        }
    }

    /// Download All, when the computer has the album's songs.
    private var saveAction: (() -> Void)? {
        guard let tracks = page?.tracks, !tracks.isEmpty, model.client != nil else { return nil }
        let name = page?.title ?? title
        return { model.saveAll(tracks, title: name) }
    }

    /// The title with the explicit mark inside the same text, so the line stays centered when it wraps.
    private var titleText: Text {
        let name = page?.title ?? title
        guard page?.explicit == true else { return Text(verbatim: name) }
        let mark = Text(Image(systemName: "e.square.fill")).foregroundStyle(.ink.opacity(0.6))
        return Text("\(name) \(mark)")
    }

    /// An album's badges, from the songs of it saved on this iPhone. Playlists keep theirs in the details line.
    private var albumBadges: [BadgeInfo] {
        guard !isPlaylist else { return [] }
        return BadgeInfo.album(songs.compactMap(\.saved).flatMap { song in
            [song.info.audioQuality].compactMap { $0 } + SeenQualities.of(song.key)
        })
    }

    private func explain(_ badge: BadgeInfo) {
        withTransaction(\.disablesAnimations, true) { badgeInfo = badge }  // the card fades in itself
    }

    /// "Hip-Hop/Rap · 2007 · Dolby Atmos · Lossless": the genre comes from songs saved on this iPhone. Apple Digital
    /// Master is only by the credits.
    @ViewBuilder
    private var detailsLine: some View {
        let saved = songs.compactMap(\.saved)
        let genre = isPlaylist ? page?.kind : saved.lazy.compactMap { $0.info.genres?.first }.first ?? page?.kind
        let text = [genre, page?.year].compactMap { $0 }.joined(separator: " · ")
        let badges = Set(saved.compactMap { $0.info.audioQuality?.losslessBadge })
        let badge = !isPlaylist || badges.isEmpty ? nil : (badges == ["Hi-Res Lossless"] ? "Hi-Res Lossless" : "Lossless")
        let marks = albumBadges.filter { $0 != .master }
        if !marks.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    if !text.isEmpty { Text(text + " ·").lineLimit(1).fixedSize() }
                    badgeMarks(marks)
                }
                VStack(spacing: 4) {  // a long genre or large text
                    if !text.isEmpty { Text(text) }
                    HStack(spacing: 4) { badgeMarks(marks) }
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.ink.opacity(0.85))
            #if DEBUG
            .onAppear { if UserDefaults.standard.bool(forKey: "previewBadge") { badgeInfo = marks.first } }
            #endif
        } else if !text.isEmpty || badge != nil {
            HStack(spacing: 4) {
                if !text.isEmpty { Text(text + (badge == nil ? "" : " ·")) }
                if let badge {
                    LosslessMarkView(width: 15, height: 9)
                    Text(badge)
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.ink.opacity(0.85))
            .accessibilityElement(children: .combine)
        }
    }

    private func badgeMarks(_ marks: [BadgeInfo]) -> some View {
        ForEach(marks) { mark in
            if mark != marks.first { Text("·").accessibilityHidden(true) }
            AlbumBadgeMark(badge: mark, open: explain)
        }
    }

    private func aboutText(_ about: String) -> some View {
        // Two lines with MORE at the end of the second, as in Apple Music; tapping shows all of it.
        Text(about)
            .font(.subheadline)
            .foregroundStyle(.ink.opacity(0.8))
            .lineLimit(aboutOpen ? nil : 2)
            .frame(maxWidth: .infinity, alignment: .leading)
            .mask {
                // The text fades out before MORE, whatever art lies behind it.
                VStack(spacing: 0) {
                    Rectangle()
                    if !aboutOpen, about.count > 90 {
                        HStack(spacing: 0) {
                            Rectangle()
                            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 28)
                            Color.clear.frame(width: moreWidth)
                        }
                        .frame(height: aboutLine)
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !aboutOpen, about.count > 90 {
                    Text("MORE")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.ink)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.smooth) { aboutOpen.toggle() } }
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(aboutOpen ? "Shows less" : "Shows all of it")
            .padding(.top, 16)
    }

    private func play(_ shown: [PageSong], shuffled: Bool) {
        let playable = shown.filter { $0.queued != nil }
        let list = shuffled ? playable.shuffled() : playable
        if let first = list.first { playSongs(list, from: first, model: model) }
    }

    private func list(_ shown: [PageSong]) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(shown) { song in
                PageSongRow(song: song, showArtwork: isPlaylist, client: model.client, isCurrent: model.isCurrent(song),
                            isPlaying: model.player.isPlaying, allowAlbumLink: isPlaylist,
                            albumArtists: isPlaylist ? nil : artists.map(\.name)) {
                    if model.isCurrent(song) { model.player.togglePlayPause() } else { playSongs(shown, from: song, model: model) }
                } playNext: {
                    if let queued = song.queued { model.enqueue(queued, next: true) }
                } addToQueue: {
                    if let queued = song.queued { model.enqueue(queued, next: false) }
                } playCopy: { copy in
                    playSongs(shown, from: song, as: copy, model: model)
                } more: {
                    if let new = PlaylistSong(song) { AddToPlaylistMenu(model: model, songs: [new]) }
                }
                Divider().overlay(.ink.opacity(0.25)).padding(.leading, 56)
            }
        }
    }

    @ViewBuilder
    private func footer(_ all: [PageSong]) -> some View {
        if all.isEmpty, loading, isPlaylistLink {
            ProgressView("Opening the playlist…")
                .tint(.ink)
                .foregroundStyle(.ink.opacity(0.8))
                .padding()
        } else if all.isEmpty, !loading, !(isPlaylistLink && problem != nil) {
            Text(isPlaylistLink ? "This playlist has no songs that can be played." : "No songs from this album are saved on this iPhone.")
                .font(.subheadline)
                .foregroundStyle(.ink.opacity(0.6))
                .padding()
        } else if !all.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                if let date = released { Text(date) }
                Text(songsAndLength(all.count, page?.duration ?? all.compactMap(\.duration).reduce(0, +)))
                if albumBadges.contains(.master) {
                    Button { explain(.master) } label: {
                        HStack(spacing: 5) {
                            if let art = BadgeArt.masterMark { BadgeArtView(art: art, height: 11).accessibilityHidden(true) }
                            Text("Apple Digital Master")
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Explains the badge")
                }
                if let copyright = page?.copyright, !copyright.isEmpty { Text(copyright) }
            }
            .font(.footnote)
            .foregroundStyle(.ink.opacity(0.6))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal)
        }
    }

    /// "February 14, 2025". The day Apple gives, whatever the phone's time zone.
    private var released: String? {
        guard let text = page?.released, let date = try? Date(text, strategy: .iso8601.year().month().day()) else { return nil }
        return date.formatted(Date.FormatStyle(date: .long, time: .omitted, timeZone: .gmt))
    }

    @ViewBuilder
    private var artistLine: some View {
        if isPlaylist {
            Text(artists.map(\.name).joined(separator: ", "))
                .font(.body)
                .foregroundStyle(.ink.opacity(0.8))
        } else if artists.count == 1, let one = artists.first {
            Button(one.name) { openArtist(one) }
                .buttonStyle(.plain)
                .font(.body)
                .foregroundStyle(.ink.opacity(0.8))
                .multilineTextAlignment(.center)
                .contentShape(Rectangle().inset(by: -9))  // easy to tap without spreading the lines
        } else {
            Menu(artists.map(\.name).joined(separator: ", ")) {
                ForEach(artists, id: \.name) { one in Button(one.name) { openArtist(one) } }
            }
            .font(.body)
            .foregroundStyle(.ink.opacity(0.8))
            .multilineTextAlignment(.center)
            .contentShape(Rectangle().inset(by: -9))
        }
    }

    private func openArtist(_ artist: PageArtist) {
        openPage(.artist(name: artist.name, id: artist.id, song: songs.first?.title))
    }

    @ViewBuilder
    private var bulkStatus: some View {
        if let bulk = model.bulk {
            HStack {
                ProgressView(value: Double(bulk.done), total: Double(max(bulk.total, 1)))
                    .frame(maxWidth: 120)
                Text("Saving \(min(bulk.done + 1, bulk.total)) of \(bulk.total)")
                    .font(.subheadline)
                    .foregroundStyle(.ink.opacity(0.8))
                Spacer()
                Button("Stop", action: model.cancelBulk)
                    .buttonStyle(.glass)
            }
            .padding(.horizontal)
        }
    }

    @ToolbarContentBuilder
    private func toolbarItems(_ shown: [PageSong]) -> some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button("Search", systemImage: "magnifyingglass") { withAnimation(.smooth) { searching = true } }
                .disabled(searching)
            Menu("Sort", systemImage: "arrow.up.arrow.down") {
                Picker("Sort", selection: $sort) {
                    ForEach(AlbumSort.allCases) { Text($0.rawValue).tag($0) }
                }
            }
            Menu("More", systemImage: "ellipsis") {
                if isPlaylist, let page, let tracks = page.tracks, !tracks.isEmpty {
                    Button("Add to Library", systemImage: "plus") { keep(page, tracks) }
                }
                Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { queueAll(shown, next: true) }
                Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") { queueAll(shown, next: false) }
                if let share = page?.share, let url = URL(string: share) {
                    ShareLink(item: url)
                }
            }
        }
    }

    /// A playlist from YouTube Music becomes one on this iPhone, and its songs are downloaded.
    private func keep(_ page: AlbumPage, _ tracks: [SearchResult]) {
        let new = model.playlists.create(page.title ?? title, songs: tracks.map { PlaylistSong($0) }, owner: artists.first?.name,
                                         link: page.share, coverPath: page.artwork)
        openPage(.saved(new))
    }

    private func queueAll(_ shown: [PageSong], next: Bool) {
        model.enqueue(shown.compactMap(\.queued), next: next, label: page?.title ?? title)
    }

    private func load() async {
        loading = true
        defer { loading = false }
        if let local = songs.first?.saved, let image = PageImages.local(local.artworkURL) { show(image) }
        do {
            page = try await model.reach { client in
                if isPlaylistLink { return try await client.playlist(id: id ?? "") }
                return try await client.album(title: title, artist: artist, id: id, song: song, duration: duration)
            }.answer
            problem = nil
        } catch {
            problem = ServerClient.describe(error)
        }
    }

    private func show(_ image: UIImage) {
        art = MeltingStill(image)
    }

    /// The animated cover, from Caches or the computer. Reduce Motion keeps the still one.
    private func loadMotion() async {
        let name = page?.title ?? title
        guard !reduceMotion, page != nil, !isPlaylist, let by = artists.first?.name,
              let file = AlbumMotionCache.url(album: name, artist: by) else { return }
        if !Library.exists(file) {
            // Without an animated cover from Apple, the Spotify canvas of one of its songs stands in.
            let tracks = page?.tracks ?? []
            guard let client = model.client,
                  let clip = await client.albumMotion(album: name, artist: by, songs: tracks.prefix(8).compactMap(\.title),
                                                      duration: tracks.count == 1 ? tracks.first?.duration : nil),
                  !Task.isCancelled,
                  (try? clip.write(to: file, options: .atomic)) != nil else { return }
        }
        let frame = await MeltingStill.frame(of: file, aspect: 1 / MeltingArt.canvas, from: 4 / 3)
        guard !Task.isCancelled else { return }
        motionStill = frame
        withAnimation(.smooth(duration: 0.5)) { motion = file }
    }
}
