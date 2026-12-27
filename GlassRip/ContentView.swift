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
    @State private var model = AppModel()
    @State private var tab = AppTab.home
    @State private var query = ""
    @State private var showSettings = false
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
        .tint(Color.primary)  // white or black selected tab, like Apple Music; the lists set their own tint
        .tabBarMinimizeBehavior(.onScrollDown)
        .environment(\.openPage, OpenPage { openMusicPage($0) })
        .modifier(PlayerAccessory(model: model) { openPlayer(.artwork) })
        .modifier(FailureAnnouncements(model: model))
        .sheet(isPresented: $showSettings) {
            SettingsView(model: model, server: $server, token: $token, onlineAddress: $onlineAddress, onlineKey: $onlineKey)
        }
        .fullScreenCover(isPresented: $showPlayer) {
            NowPlayingView(model: model, panel: openPanel, showSpeed: openSpeed)
                .environment(\.openPage, OpenPage { openMusicPage($0) })
        }
        .onAppear(perform: firstAppear)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await model.route.refresh() } }
        }
        .onOpenURL(perform: offerPairing)
        .alert("Use This Computer Away from Home?", isPresented: isPairing, presenting: pairing) { offer in
            Button("Use") {
                model.route.pair(offer)
                showSettings = true
                Task { await model.checkServer() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { offer in
            Text("When your computer's address at home doesn't answer, GlassRip will use \(offer.host). Continue only if you scanned this code from GlassRip on your own computer.")
        }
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

    private var isPairing: Binding<Bool> {
        Binding(get: { pairing != nil }, set: { if !$0 { pairing = nil } })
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
        if defaults.bool(forKey: "previewError") {
            tab = .search
            model.showNotice(Notice(kind: .error, message: "YouTube refused the audio download (HTTP 403), so this is a provider problem, not Spotify.",
                                    detail: "ERROR: unable to download video data: HTTP Error 403: Forbidden"))
        }
    }
}

// MARK: - Home and Library

/// Home shows what is saving and the five most recent songs; Library lists every saved song.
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
                    songs("Recently Added", Array(model.tracks.prefix(5)), queue: model.tracks)
                    if model.tracks.count > 5 {
                        Button("See All \(model.tracks.count) Songs", systemImage: "square.stack", action: showLibrary)
                    }
                }
                .navigationTitle("Home")
                .navigationDestination(for: MusicPage.self) { MusicPageView(model: model, page: $0) }
                .libraryChrome(openSettings: openSettings, reload: model.reload)
                .animation(.smooth, value: model.saving.map(\.id))
            } else {
                List {
                    updateStatus
                    if search.isEmpty { savingSection }
                    songs("Songs", filtered, queue: filtered, isSearching: !search.isEmpty)
                }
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

    private func songs(_ title: String, _ tracks: [Track], queue: [Track], isSearching: Bool = false) -> some View {
        LibrarySection(title: title, tracks: tracks, isSearching: isSearching, player: model.player, favorites: favorites,
                       play: { model.play($0, in: queue) }, openPlayer: openPlayer,
                       delete: { model.delete($0) }, showSearch: showSearch, updateDetails: updateDetails,
                       enqueue: { model.enqueue(.saved($0), next: $1) })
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
    let title: String
    let tracks: [Track]
    let isSearching: Bool
    let player: Player
    let favorites: String
    let play: (Track) -> Void
    let openPlayer: (NowPlayingView.Panel) -> Void
    let delete: (Track) -> Void
    let showSearch: () -> Void
    let updateDetails: (Track) -> Void
    let enqueue: (Track, Bool) -> Void
    @Environment(\.openPage) private var openPage

    var body: some View {
        Section {
            if tracks.isEmpty {
                if isSearching {
                    ContentUnavailableView.search
                } else {
                    ContentUnavailableView {
                        Label("Nothing saved yet", systemImage: "music.note.list")
                    } description: {
                        Text("Search for a song and play it. Everything you play is saved here automatically and plays even when your computer is off.")
                    } actions: {
                        Button("Search", action: showSearch)
                            .buttonStyle(.glassProminent)
                    }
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
                         togglePlay: {
                             if player.isCurrent(track) { player.togglePlayPause() } else { play(track) }
                         })
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash", role: .destructive) { delete(track) }
                    }
                    .contextMenu {
                        Button("Play", systemImage: "play") { play(track) }
                        Button("Play with Lyrics", systemImage: "quote.bubble") {
                            if !player.isCurrent(track) { play(track) }
                            openPlayer(.lyrics)
                        }
                        .disabled(!track.hasLyrics)
                        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { enqueue(track, true) }
                        Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") { enqueue(track, false) }
                        GoToButtons(album: MusicPage.albumPage(of: track), artists: MusicPage.artistPages(of: track)) { openPage($0) }
                        Button("Update Details", systemImage: "arrow.clockwise") { updateDetails(track) }
                        ShareLink(item: track.audioURL)
                        Button("Delete", systemImage: "trash", role: .destructive) { delete(track) }
                    }
            }
        } header: {
            if !tracks.isEmpty { Text(title) }
        }
    }
}

private struct TrackRow: View {
    let track: Track
    let isCurrent: Bool
    let isPlaying: Bool
    let isFavorite: Bool
    let open: () -> Void
    let togglePlay: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: open) {
                HStack(spacing: 12) {
                    ArtworkView(url: track.artworkURL, size: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(track.title)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(isCurrent ? Color.accentColor : Color.primary)
                            .rowLineLimit(2)
                        if let artist = track.artist {
                            Text(artist)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .rowLineLimit(1)
                        }
                        if let album = track.album {
                            Text(album)
                                .font(.caption)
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

            Button(action: togglePlay) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
            .accessibilityLabel(isPlaying ? "Pause \(track.title)" : "Play \(track.title)")
        }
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

struct ArtworkView: View {
    let url: URL?
    var size: CGFloat
    var cornerRadius: CGFloat = 10
    private static let cache = NSCache<NSURL, UIImage>()

    /// Call after replacing a track's artwork file.
    static func forget(_ audio: URL) {
        for url in Library.artworkURLs(for: audio) { cache.removeObject(forKey: url as NSURL) }
    }

    private var image: UIImage? {
        guard let url else { return nil }
        if let cached = Self.cache.object(forKey: url as NSURL) { return cached }
        guard let image = UIImage(contentsOfFile: url.path(percentEncoded: false)) else { return nil }
        Self.cache.setObject(image, forKey: url as NSURL)
        return image
    }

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
            guard let client, let data = try? await client.data(path: path), let loaded = UIImage(data: data) else { return }
            Self.cache.setObject(loaded, forKey: path as NSString)
            image = loaded
        }
    }
}

#Preview {
    ContentView()
}
