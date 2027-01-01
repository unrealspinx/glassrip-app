import ImageIO
import SwiftUI
import UIKit

enum AppTab: Hashable { case home, library, search }

/// Apple Music's layout: Home, Library and a separate Search tab, with the mini player in the tab
/// bar's accessory. Search streams from the computer; Home and Library hold what is saved on the iPhone.
struct ContentView: View {
    @AppStorage("serverAddress") private var server = ""
    @AppStorage("serverToken") private var token = ""
    @AppStorage("onlineAddress") private var onlineAddress = ""
    @AppStorage("onlineKey") private var onlineKey = ""
    @State private var model = AppModel.shared
    @State private var tab = AppTab.home
    @State private var query = ""
    @State private var showSettings = false
    @State private var previewEqualizer = false  // screenshot workflow
    @State private var previewSources = false
    @State private var showPlayer = false
    @State private var openPanel = NowPlayingView.Panel.artwork
    @State private var openSpeed = false
    @State private var homePath: [MusicPage] = []
    @State private var libraryPath: [MusicPage] = []
    @State private var searchPath: [MusicPage] = []
    @State private var pairing: ServerRoute.Pairing?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView(selection: $tab) {
            Tab("Home", systemImage: "house.fill", value: AppTab.home) {
                LibraryTab(model: model, isHome: true, path: $homePath, openPlayer: openPlayer, openSettings: { showSettings = true },
                           showLibrary: { tab = .library }, showSearch: { tab = .search }, updateDetails: updateDetails)
            }
            Tab("Library", systemImage: "square.stack.fill", value: AppTab.library) {
                LibraryTab(model: model, isHome: false, path: $libraryPath, openPlayer: openPlayer, openSettings: { showSettings = true },
                           showLibrary: {}, showSearch: { tab = .search }, updateDetails: updateDetails)
            }
            Tab(value: AppTab.search, role: .search) {
                SearchTab(model: model, query: $query, path: $searchPath, hasServer: !(server.isEmpty && onlineAddress.isEmpty), openSettings: { showSettings = true })
            }
        }
        .tint(model.lightPages.isEmpty ? Color.primary : .black)  // white or black selected tab, like Apple Music; the lists set their own tint
        .tabBarMinimizeBehavior(.onScrollDown)
        .environment(\.openPage, OpenPage { openMusicPage($0) })
        .modifier(PlayerAccessory(model: model) { openPlayer(.artwork) })
        .modifier(FailureAnnouncements(model: model))
        .modifier(RestartAlert(model: model, isActive: !showSettings && !showPlayer))
        .modifier(CopyAlert(model: model, isActive: !showPlayer))
        #if DEBUG
        .sheet(isPresented: $previewEqualizer) { NavigationStack { EqualizerView() } }
        .sheet(isPresented: $previewSources) { NavigationStack { SourcesView(model: model) } }
        #endif
        .sheet(isPresented: $showSettings) {
            SettingsView(model: model, server: $server, token: $token, onlineAddress: $onlineAddress, onlineKey: $onlineKey)
        }
        .fullScreenCover(isPresented: $showPlayer) {
            NowPlayingView(model: model, panel: openPanel, showSpeed: openSpeed)
                .environment(\.openPage, OpenPage { openMusicPage($0) })
        }
        .onAppear(perform: firstAppear)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            if let track = model.player.current { model.restoreDetails(of: track) }
            Task { await model.route.refresh() }
        }
        .onOpenURL(perform: offerPairing)
        .modifier(PairingQuestion(offer: $pairing) { offer in
            model.route.pair(offer)
            showSettings = true
            Task { await model.checkServer() }
        })
        .onChange(of: model.request != nil && model.request?.failure == nil) { _, preparing in
            // Spotify tracks can take half a minute to prepare with nothing playing; auto-lock would suspend the app.
            UIApplication.shared.isIdleTimerDisabled = preparing
        }
    }

    /// Opens an artist or album page on the tab being used, closing the player if it is open.
    private func openMusicPage(_ page: MusicPage) {
        showPlayer = false
        switch tab {
        case .home: homePath.append(page)
        case .library: libraryPath.append(page)
        case .search: searchPath.append(page)
        }
    }

    private func openPlayer(_ panel: NowPlayingView.Panel) {
        openPanel = panel
        showPlayer = true
    }

    /// The code from GlassRip on the computer was scanned with the Camera.
    private func offerPairing(_ url: URL) {
        guard let offer = ServerRoute.Pairing(url) else { return }
        let covered = showSettings || showPlayer
        showSettings = false
        showPlayer = false
        Task {
            if covered { try? await Task.sleep(for: .milliseconds(700)) }  // an alert can't appear over a closing sheet
            pairing = offer
        }
    }

    private func updateDetails(_ track: Track) {
        Task { await model.updateDetails(of: [track]) }
    }

    private func firstAppear() {
        model.reload()
        // Launch arguments for testing in the simulator; ignored otherwise.
        let defaults = UserDefaults.standard
        switch defaults.string(forKey: "previewTab") {
        case "library": tab = .library
        case "search": tab = .search
        default: break
        }
        if defaults.bool(forKey: "previewPlayFirst"), let first = model.tracks.first { model.play(first, in: model.tracks) }
        if defaults.bool(forKey: "previewPlayLast"), let last = model.tracks.last { model.play(last, in: model.tracks) }
        if let name = defaults.string(forKey: "previewPlayName"), let track = model.tracks.first(where: { $0.fileName == name }) {
            model.play(track, in: model.tracks)
        }
        if let panel = defaults.string(forKey: "previewPlayer") {
            openPlayer(panel == "lyrics" ? .lyrics : panel == "queue" ? .queue : .artwork)
        }
        if let text = defaults.string(forKey: "previewQuery") {
            tab = .search
            query = text
        }
        if let link = defaults.string(forKey: "previewStream") {
            tab = .search
            model.playLink(link)
            showPlayer = false
            Task {  // the player closes while nothing is playing
                while model.player.current == nil { try? await Task.sleep(for: .milliseconds(200)) }
                if let panel = defaults.string(forKey: "previewPlayer") { openPlayer(panel == "lyrics" ? .lyrics : .artwork) }
            }
        }
        if defaults.bool(forKey: "previewCopyOff") {
            Task {  // turn the song's Dolby Atmos switch off while it plays
                while model.player.current?.info.audioQuality?.atmos != true { try? await Task.sleep(for: .milliseconds(200)) }
                try? await Task.sleep(for: .seconds(4))
                if let track = model.player.current { model.setCopy(.ordinary, for: track) }
            }
        }
        if defaults.bool(forKey: "previewDownload") {
            Task {  // choose Download in the player's menu once the song is streaming
                while true {
                    if let track = model.player.current, model.canDownload(track) { return model.download(track) }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
        if defaults.bool(forKey: "previewRetry") {
            Task {  // press Try Again after the stream has failed
                while model.player.failure == nil { try? await Task.sleep(for: .seconds(1)) }
                try? await Task.sleep(for: .seconds(8))
                model.player.resume()
            }
        }
        let seek = defaults.double(forKey: "previewSeek")
        let switchTo = defaults.string(forKey: "previewSwitchTo")
        if seek > 0 || switchTo != nil {
            Task {  // seek past what has arrived, pause, resume, then play something else while it saves
                try? await Task.sleep(for: .seconds(4))
                if seek > 0 { model.player.seek(to: seek) }
                try? await Task.sleep(for: .seconds(1))
                model.player.pause()
                try? await Task.sleep(for: .seconds(1))
                model.player.resume()
                try? await Task.sleep(for: .seconds(2))
                if let switchTo, let track = model.tracks.first(where: { $0.fileName == switchTo }) {
                    model.play(track, in: model.tracks)
                }
            }
        }
        if defaults.bool(forKey: "previewUpdate") {
            Task { await model.updateDetails(of: model.tracks) }
        }
        if defaults.bool(forKey: "previewSpeed") {
            model.player.setSpeed(0.9)
            openSpeed = true
            openPlayer(.artwork)
        }
        if defaults.bool(forKey: "previewSettings") { showSettings = true }
        if defaults.bool(forKey: "previewRestart") {
            showSettings = true
            Task {
                try? await Task.sleep(for: .seconds(1))
                await model.restartServer()
            }
        }
        if let name = defaults.string(forKey: "previewPage") {
            openMusicPage(name == "artist" ? .artist(name: "Sample Artist", id: "UCstub", song: nil)
                          : .album(title: name, artist: "Sample Artist", id: "MPREstub", song: nil, duration: nil))
        }
        #if DEBUG
        previewSources = defaults.bool(forKey: "previewSources")
        if defaults.bool(forKey: "previewEqualizer") {
            Equalizer.shared.isOn = true
            Equalizer.shared.gains = Equalizer.Preset.rock.gains
            previewEqualizer = true
        }
        let clock = defaults.double(forKey: "previewClock")
        if clock > 0 { Task { await model.player.logClock(at: clock) } }
        #endif
        if defaults.bool(forKey: "previewError") {
            tab = .search
            model.showNotice(Notice(kind: .error, message: "YouTube refused the audio download (HTTP 403), so this is a provider problem, not Spotify.",
                                    detail: "ERROR: unable to download video data: HTTP Error 403: Forbidden"))
        }
    }
}

// MARK: - Home and Library

/// Home shows what is downloading and shelves of recent songs and albums; Library lists every saved song.
private struct LibraryTab: View {
    let model: AppModel
    let isHome: Bool
    @Binding var path: [MusicPage]
    let openPlayer: (NowPlayingView.Panel) -> Void
    let openSettings: () -> Void
    let showLibrary: () -> Void
    let showSearch: () -> Void
    let updateDetails: (Track) -> Void
    @State private var search = ""
    @AppStorage(Favorites.key) private var favorites = ""

    private var filtered: [Track] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return model.tracks }
        return model.tracks.filter { track in
            [track.title, track.artist ?? "", track.album ?? ""].contains { $0.localizedStandardContains(query) }
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            if isHome {
                List {
                    updateStatus
                    savingSection
                    if model.tracks.isEmpty {
                        songs([])
                    } else {
                        Shelf(title: "Recently Added", open: showLibrary) {
                            ForEach(model.tracks.prefix(12)) { songTile($0) }
                        }
                        if !albums.isEmpty {
                            Shelf(title: "Albums", open: nil) {
                                ForEach(albums.prefix(12)) { albumTile($0) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
                .navigationTitle("Home")
                .navigationDestination(for: MusicPage.self) { MusicPageView(model: model, page: $0) }
                .libraryChrome(openSettings: openSettings, reload: model.reload)
                .animation(.smooth, value: model.saving.map(\.id))
            } else {
                List {
                    updateStatus
                    if search.isEmpty { savingSection }
                    songs(filtered, isSearching: !search.isEmpty)
                }
                .listStyle(.plain)
                .navigationTitle("Library")
                .navigationDestination(for: MusicPage.self) { MusicPageView(model: model, page: $0) }
                .searchable(text: $search, prompt: "Search library")
                .libraryChrome(openSettings: openSettings, reload: model.reload)
                .animation(.smooth, value: model.saving.map(\.id))
            }
        }
    }

    @ViewBuilder
    private var savingSection: some View {
        let downloading = model.saving.filter { model.downloadKeys.contains($0.track.key ?? "") }
        if !downloading.isEmpty {
            Section {
                ForEach(downloading) { item in
                    SavingRow(item: item, isCurrent: model.player.isCurrent(item.track)) {
                        if model.player.isCurrent(item.track) { openPlayer(.artwork) } else { model.play(item.track, in: [item.track]) }
                    }
                    .swipeActions(edge: .trailing) {
                        Button("Cancel Download", systemImage: "xmark", role: .destructive) { model.cancelSaving(item) }
                    }
                }
            } header: {
                Text("Downloading")
            } footer: {
                Text("Songs join your library when the whole file has arrived. Songs you only stream aren't kept: choose Download in the player's ··· menu to keep one.")
            }
        }
    }

    /// Shown while "Update Details" runs, and its result until dismissed.
    @ViewBuilder
    private var updateStatus: some View {
        if let progress = model.updateProgress {
            Label { Text(progress) } icon: { ProgressView() }
        } else if let notice = model.updateNotice {
            HStack(alignment: .top) {
                NoticeView(notice: notice)
                Spacer(minLength: 0)
                Button("Dismiss", systemImage: "xmark", action: model.dismissUpdateNotice)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .frame(width: 44, height: 44)
            }
        }
    }

    private func songs(_ tracks: [Track], isSearching: Bool = false) -> some View {
        LibrarySection(model: model, tracks: tracks, isSearching: isSearching, favorites: favorites,
                       openPlayer: openPlayer, showSearch: showSearch, updateDetails: updateDetails)
    }

    /// The newest saved song of each album.
    private var albums: [Track] {
        var seen = Set<String>()
        return model.tracks.filter { track in
            guard let album = track.album, !album.isEmpty else { return false }
            let artist = track.info.albumArtist ?? track.info.artists?.first ?? ""
            return seen.insert((album + "\n" + artist).lowercased()).inserted
        }
    }

    private func songTile(_ track: Track) -> some View {
        let play = { model.play(track, in: model.tracks) }
        return Button {
            if model.player.isCurrent(track) { openPlayer(.artwork) } else { play() }
        } label: {
            AlbumTile(title: track.title, subtitle: track.artist, path: nil, localArtwork: track.artworkURL, client: model.client)
        }
        .buttonStyle(.plain)
        .accessibilityHint(model.player.isCurrent(track) ? "Opens the player" : "Plays this track")
        .contextMenu {
            SongMenu(model: model, track: track, play: play, openPlayer: openPlayer, updateDetails: updateDetails)
        }
    }

    private func albumTile(_ track: Track) -> some View {
        Button {
            if let page = MusicPage.albumPage(of: track) { path.append(page) }
        } label: {
            AlbumTile(title: track.album ?? "", subtitle: track.info.albumArtist ?? track.info.artists?.first,
                      path: nil, localArtwork: track.artworkURL, client: model.client)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens the album")
    }
}

/// A title above a row of covers that scrolls sideways, like the ones on Apple Music's Home.
private struct Shelf<Tiles: View>: View {
    let title: String
    var open: (() -> Void)?
    @ViewBuilder let tiles: () -> Tiles

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Group {
                if let open {
                    Button(action: open) {
                        HStack(spacing: 5) {
                            Text(title)
                            Image(systemName: "chevron.right")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Shows all songs")
                } else {
                    Text(title)
                }
            }
            .font(.title3.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
            .padding(.horizontal, 20)

            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 14) { tiles() }
                    .scrollTargetLayout()
            }
            .contentMargins(.horizontal, 20, for: .scrollContent)
            .scrollTargetBehavior(.viewAligned)
            .scrollIndicators(.hidden)
        }
        .padding(.vertical, 10)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
    }
}

private struct SavingRow: View {
    let item: SavingItem
    let isCurrent: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ArtworkView(url: item.track.artworkURL, size: 52)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.track.title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                        .rowLineLimit(1)
                    if let artist = item.track.artist {
                        Text(artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .rowLineLimit(1)
                    }
                    ProgressView(value: item.fraction)
                        .accessibilityHidden(true)  // the text below says the same
                    Text("Downloading \(Int(item.fraction * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint(isCurrent ? "Opens the player" : "Plays this track while it saves")
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

struct NoticeView: View {
    let notice: Notice

    private var icon: (name: String, color: Color) {
        switch notice.kind {
        case .success: ("checkmark.circle.fill", Color.green)
        case .warning: ("exclamationmark.circle.fill", Color.orange)
        case .error: ("exclamationmark.triangle.fill", Color.red)
        }
    }

    /// The icon and its color carry this on screen.
    private var spokenKind: String {
        switch notice.kind {
        case .success: ""
        case .warning: "Warning. "
        case .error: "Error. "
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(notice.message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: icon.name)
                    .foregroundStyle(icon.color)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenKind + notice.message)
            if let detail = notice.detail, !detail.isEmpty {
                if notice.kind == .success {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    DisclosureGroup("Details") {
                        Text(detail)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .font(.caption)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Library

private struct LibrarySection: View {
    let model: AppModel
    let tracks: [Track]
    let isSearching: Bool
    let favorites: String
    let openPlayer: (NowPlayingView.Panel) -> Void
    let showSearch: () -> Void
    let updateDetails: (Track) -> Void
    private var player: Player { model.player }

    var body: some View {
        Section {
            if tracks.isEmpty {
                if isSearching {
                    ContentUnavailableView.search
                } else {
                    ContentUnavailableView {
                        Label("Nothing saved yet", systemImage: "music.note.list")
                    } description: {
                        Text("Search for a song and play it, then choose Download in the player's ··· menu. Downloaded songs play even when your computer is off.")
                    } actions: {
                        Button("Search", action: showSearch)
                            .buttonStyle(.glassProminent)
                    }
                    .listRowSeparator(.hidden)
                }
            }
            ForEach(tracks) { track in
                TrackRow(track: track,
                         isCurrent: player.isCurrent(track),
                         isPlaying: player.isCurrent(track) && player.isPlaying,
                         isFavorite: Favorites.contains(track, in: favorites),
                         open: {
                             if player.isCurrent(track) { openPlayer(.artwork) } else { play(track) }
                         },
                         menu: { menu(track) })
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash", role: .destructive) { model.delete(track) }
                    }
                    .contextMenu { menu(track) }
            }
        }
    }

    private func play(_ track: Track) { model.play(track, in: tracks) }

    private func menu(_ track: Track) -> some View {
        SongMenu(model: model, track: track, play: { play(track) }, openPlayer: openPlayer, updateDetails: updateDetails)
    }
}

/// What can be done with a saved song, for its ··· button and for touching and holding it.
private struct SongMenu: View {
    let model: AppModel
    let track: Track
    let play: () -> Void
    let openPlayer: (NowPlayingView.Panel) -> Void
    let updateDetails: (Track) -> Void
    @Environment(\.openPage) private var openPage

    var body: some View {
        Button("Play", systemImage: "play", action: play)
        Button("Play with Lyrics", systemImage: "quote.bubble") {
            if !model.player.isCurrent(track) { play() }
            openPlayer(.lyrics)
        }
        .disabled(!track.hasLyrics)
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { model.enqueue(.saved(track), next: true) }
        Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") { model.enqueue(.saved(track), next: false) }
        GoToButtons(album: MusicPage.albumPage(of: track), artists: MusicPage.artistPages(of: track)) { openPage($0) }
        Button("Update Details", systemImage: "arrow.clockwise") { updateDetails(track) }
        ShareLink(item: track.audioURL)
        Button("Delete", systemImage: "trash", role: .destructive) { model.delete(track) }
    }
}

private struct TrackRow<MenuItems: View>: View {
    let track: Track
    let isCurrent: Bool
    let isPlaying: Bool
    let isFavorite: Bool
    let open: () -> Void
    @ViewBuilder let menu: () -> MenuItems

    var body: some View {
        HStack(spacing: 4) {
            Button(action: open) {
                HStack(spacing: 12) {
                    ArtworkView(url: track.artworkURL, size: 48, cornerRadius: 6)
                        .overlay { if isCurrent { PlayingMark(isPlaying: isPlaying) } }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.body)
                            .rowLineLimit(1)
                        if let artist = track.artist {
                            Text(artist)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .rowLineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                    if isFavorite {
                        Image(systemName: "star.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Favorite")
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isCurrent ? "Opens the player" : "Plays this track")
            .accessibilityAddTraits(isCurrent ? .isSelected : [])

            RowMenu(title: track.title, items: menu)
        }
    }
}

/// The ··· button at the end of a song's row.
struct RowMenu<Items: View>: View {
    let title: String
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) {
            Image(systemName: "ellipsis")
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .accessibilityLabel("More for \(title)")
    }
}

/// Moving bars over the cover of the song that is playing.
struct PlayingMark: View {
    let isPlaying: Bool
    var cornerRadius: CGFloat = 6
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
            Image(systemName: "waveform")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
                .symbolEffect(.variableColor.iterative, isActive: isPlaying && !reduceMotion)
        }
        .clipShape(.rect(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
    }
}

/// Shows the mini player above the tab bar while something is playing.
/// The mini player sits in the tab bar's accessory while something is preparing or playing.
private struct PlayerAccessory: ViewModifier {
    let model: AppModel
    let open: () -> Void

    func body(content: Content) -> some View {
        let shown = model.request != nil || model.player.current != nil
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: shown) { MiniPlayer(model: model, open: open) }
        } else if shown {
            content.tabViewBottomAccessory { MiniPlayer(model: model, open: open) }
        } else {
            content
        }
    }
}

private extension View {
    func libraryChrome(openSettings: @escaping () -> Void, reload: @escaping () -> Void) -> some View {
        tint(.blue)
            .scrollDismissesKeyboard(.interactively)
            .refreshable { reload() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Server settings", systemImage: "gearshape", action: openSettings)
                }
            }
    }
}

/// Counts artwork files replaced while the app runs, so covers on screen load again.
@MainActor @Observable
final class ArtworkChanges {
    static let shared = ArtworkChanges()
    var count = 0
}

/// A saved song's cover, read at the size it is shown and away from the main thread, so lists scroll smoothly.
struct ArtworkView: View {
    let url: URL?
    var size: CGFloat
    var cornerRadius: CGFloat = 10
    /// Set where the same cover appears at two sizes, so it moves between them.
    var morph: Namespace.ID?
    @State private var loaded: Loaded?
    private static let small = NSCache<NSURL, UIImage>()
    private static let large = NSCache<NSURL, UIImage>()

    private struct Loaded {
        let url: URL
        let image: UIImage?
    }

    private struct Request: Hashable {
        let url: URL?
        let isLarge: Bool
        let changes: Int
    }

    /// Call after replacing a track's artwork file.
    @MainActor static func forget(_ audio: URL) {
        for url in Library.artworkURLs(for: audio) {
            small.removeObject(forKey: url as NSURL)
            large.removeObject(forKey: url as NSURL)
        }
        ArtworkChanges.shared.count += 1
    }

    private var isLarge: Bool { size > 200 }

    private var image: UIImage? {
        guard let url else { return nil }
        let key = url as NSURL
        let exact = isLarge ? Self.large.object(forKey: key) : Self.small.object(forKey: key)
        if let exact { return exact }
        if let loaded, loaded.url == url, let image = loaded.image { return image }
        return isLarge ? Self.small.object(forKey: key) : Self.large.object(forKey: key)
    }

    var body: some View {
        Color.clear
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else if url == nil || loaded?.url == url {
                    ArtworkPlaceholder(size: size)
                } else {
                    Rectangle().fill(.quaternary)  // still loading
                }
            }
            .clipShape(.rect(cornerRadius: cornerRadius))
            .morphing("cover", in: morph)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
            .task(id: Request(url: url, isLarge: isLarge, changes: ArtworkChanges.shared.count)) { await load() }
    }

    private func load() async {
        guard let url else { return }
        let cache = isLarge ? Self.large : Self.small
        guard cache.object(forKey: url as NSURL) == nil else { return }
        let pixels = isLarge ? 1400 : 640
        let image = await Task.detached(priority: .userInitiated) { Self.read(url, pixels: pixels) }.value
        guard !Task.isCancelled else { return }
        if let image { cache.setObject(image, forKey: url as NSURL) }
        loaded = Loaded(url: url, image: image)
    }

    nonisolated static func read(_ url: URL, pixels: Int) -> UIImage? {
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceShouldCacheImmediately: true,
                                        kCGImageSourceThumbnailMaxPixelSize: pixels]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }
}

extension View {
    /// Moves this view to and from the one with the same name when one replaces the other.
    @ViewBuilder
    func morphing(_ name: String, in space: Namespace.ID?, properties: MatchedGeometryProperties = .frame,
                  anchor: UnitPoint = .center) -> some View {
        if let space {
            matchedGeometryEffect(id: name, in: space, properties: properties, anchor: anchor)
        } else {
            self
        }
    }
}

struct ArtworkPlaceholder: View {
    let size: CGFloat

    var body: some View {
        ZStack {
            LinearGradient(colors: [.indigo.opacity(0.75), .teal.opacity(0.55)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "music.note")
                .font(.system(size: size * 0.38, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))
        }
    }
}

/// Artwork of a search result, loaded through the computer (`art/<key>`) with the token.
struct RemoteArtwork: View {
    let path: String?
    let client: ServerClient?
    var size: CGFloat
    var cornerRadius: CGFloat = 8
    @State private var image: UIImage?
    private static let cache = NSCache<NSString, UIImage>()

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ArtworkPlaceholder(size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(.rect(cornerRadius: cornerRadius))
        .accessibilityHidden(true)
        .task(id: path) {
            guard let path else {
                image = nil
                return
            }
            if let cached = Self.cache.object(forKey: path as NSString) {
                image = cached
                return
            }
            image = nil
            guard let raw = await PageImages.fetch(path, client: client) else { return }
            let loaded = await raw.byPreparingForDisplay() ?? raw  // decoded away from the main thread
            guard !Task.isCancelled else { return }
            Self.cache.setObject(loaded, forKey: path as NSString)
            image = loaded
        }
    }
}

#Preview {
    ContentView()
}
