import SwiftUI
import UIKit

/// Search YouTube Music (JioSaavn if that has nothing) through the computer, or paste a track link, and play.
struct SearchTab: View {
    let model: AppModel
    @Binding var query: String
    @Binding var path: [MusicPage]
    let hasServer: Bool
    let openSettings: () -> Void

    @Environment(\.openPage) private var openPage
    @State private var results: [SearchResult] = []
    @State private var resultsQuery = ""
    @State private var isSearching = false
    @State private var searchNotice: Notice?
    @State private var sourceNotice: String?
    /// While clean songs in the results may still be replaced by their explicit versions: the final results.
    @State private var settling: Task<[SearchResult]?, Never>?
    /// The artist named exactly what was searched, shown above the songs, and the search it belongs to.
    @State private var hits: SearchHits?
    @State private var hitsQuery = ""
    /// What was last searched for: the same text again isn't someone typing.
    @State private var lastText = ""
    @State private var waiting = false
    @State private var submitted = false
    @AppStorage("recentSearches") private var recent = ""

    private var text: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isLink: Bool { TrackID.looksLikeLink(text) }
    /// The playlist a pasted link names, and whether the link names a song in it too.
    private var playlist: String? { isLink ? TrackID.playlistID(in: TrackID.normalizedLink(text)) : nil }
    private var isOnlyPlaylist: Bool { playlist != nil && TrackID.key(for: TrackID.normalizedLink(text)) == nil }
    /// A Spotify playlist is brought over, not played.
    private var isImport: Bool { isLink && TrackID.isSpotifyPlaylist(TrackID.normalizedLink(text)) }
    /// What the results belong to.
    private var request: String { text }
    private var recentList: [String] { recent.components(separatedBy: "\n").filter { !$0.isEmpty } }

    /// The song most likely to be tapped next: a pasted link, or the first result not saved yet.
    private var lookAheadLink: String? {
        if isLink {
            guard !isOnlyPlaylist, !isImport else { return nil }
            let link = TrackID.normalizedLink(text)
            return model.track(forKey: model.key(forLink: link)) == nil ? link : nil
        }
        return results.first { model.track(forKey: $0.key) == nil && model.savingItem(forKey: $0.key) == nil }?.url
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let notice = model.notice {
                    Section {
                        NoticeView(notice: notice)
                    }
                }
                if !hasServer {
                    Section {
                        ContentUnavailableView {
                            Label("Connect your computer", systemImage: "desktopcomputer")
                        } description: {
                            Text("Search and new tracks come from the GlassRip server on your computer. Saved tracks play without it.")
                        } actions: {
                            Button("Set Up", action: openSettings)
                                .buttonStyle(.glassProminent)
                        }
                    }
                }
                if isImport {
                    importSection
                } else if isLink {
                    if let playlist { playlistSection(playlist) }
                    if !isOnlyPlaylist { linkSection }
                } else if text.isEmpty {
                    recentSection
                } else {
                    resultsSection
                }
            }
            .listStyle(.plain)
            .navigationTitle("Search")
            .navigationDestination(for: MusicPage.self) { MusicPageView(model: model, page: $0) }
            .tint(.blue)  // the tab bar's tint is black or white, like Apple Music; buttons in the list stay blue
            .searchable(text: $query, prompt: "Songs, artists or a link")
            .onSubmit(of: .search, submit)
            .scrollDismissesKeyboard(.immediately)
            .task(id: request) { await search(text) }
            .task(id: lookAheadLink) {
                guard let link = lookAheadLink else { return }
                if isLink, TrackID.key(for: link) != nil {
                    // A pasted link: the computer starts preparing it at once, so a tap only has to download.
                    return await model.prepareAhead(link)
                }
                // A result: once it has been on screen a moment, the computer starts finding its audio, artwork
                // and lyrics. YouTube's own required wait passes meanwhile.
                guard (try? await Task.sleep(for: .milliseconds(600))) != nil else { return }
                await model.lookAhead(link)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "gearshape", action: openSettings)
                }
            }
        }
    }

    // MARK: Sections

    private func playlistSection(_ id: String) -> some View {
        Section {
            NavigationLink(value: MusicPage.playlist(id: id)) {
                HStack(spacing: 12) {
                    Image(systemName: "music.note.list")
                        .font(.title)
                        .foregroundStyle(.tint)
                        .frame(width: 40)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Open Playlist")
                            .font(.body.weight(.semibold))
                        Text("All its songs, from YouTube Music")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 44)
            }
            .disabled(!hasServer)
        } footer: {
            if isOnlyPlaylist { Text("A private playlist can't be opened. Set it to Unlisted or Public in YouTube Music first.") }
        }
    }

    private var importSection: some View {
        Section {
            Button { model.playlists.importing = .link(TrackID.normalizedLink(text)) } label: {
                HStack(spacing: 12) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.title)
                        .foregroundStyle(.tint)
                        .frame(width: 40)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Import Playlist")
                            .font(.body.weight(.semibold))
                        Text("Its name, cover and songs, from Spotify")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasServer)
        } footer: {
            Text("The playlist has to be public on Spotify while it is read.")
        }
    }

    private var linkSection: some View {
        let key = model.key(forLink: TrackID.normalizedLink(text))
        let saved = model.track(forKey: key) != nil
        return Section {
            Button {
                model.playLink(text)
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: "play.circle.fill")
                        .font(.largeTitle)
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Play This Link")
                            .font(.body.weight(.semibold))
                        Text(URL(string: TrackID.normalizedLink(text))?.host() ?? text)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        StateLabel(state: saved ? .saved : .computer)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!hasServer && !saved)
        } footer: {
            Text("One track from JioSaavn, YouTube, YouTube Music or Spotify, or a YouTube Music playlist. Tidal links are accepted, but the server can't stream them yet.")
        }
    }

    @ViewBuilder
    private var recentSection: some View {
        if !recentList.isEmpty {
            Section {
                ForEach(recentList, id: \.self) { item in
                    Button {
                        query = item
                    } label: {
                        Label(item, systemImage: "clock.arrow.circlepath")
                            .foregroundStyle(.primary)
                    }
                }
            } header: {
                HStack {
                    Text("Recent Searches")
                    Spacer()
                    Button("Clear") { recent = "" }
                        .font(.subheadline)
                        .accessibilityLabel("Clear recent searches")
                }
            }
        } else if hasServer {
            Section {
                ContentUnavailableView("Play anything", systemImage: "music.magnifyingglass",
                                       description: Text("Search for a song or paste a link. It plays as soon as your computer has it ready."))
                    .listRowSeparator(.hidden)
            }
            .listSectionSeparator(.hidden)
        }
    }

    @ViewBuilder
    private var resultsSection: some View {
        if let album = hits?.album, hitsQuery == request, searchNotice == nil {
            Section { albumCard(album) }
        }
        if let artistHit = hits?.artist, hitsQuery == request, searchNotice == nil {
            Section {
                NavigationLink(value: MusicPage.artist(name: artistHit.name, id: artistHit.id, song: nil)) {
                    HStack(spacing: 12) {
                        RemoteArtwork(path: artistHit.image, client: model.client, size: 64, cornerRadius: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(artistHit.name)
                                .font(.body.weight(.semibold))
                                .lineLimit(2)
                            Text("Artist")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityHint("Opens the artist's page")
            }
        }
        if let searchNotice {
            Section {
                NoticeView(notice: searchNotice)
                if !model.tracks.isEmpty {
                    Text("Tracks saved on this iPhone still play from the Library.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        } else if results.isEmpty, hasServer {
            Section {
                if isSearching || resultsQuery != request {
                    HStack(spacing: 10) {
                        ProgressView()
                            .accessibilityHidden(true)
                        Text("Searching…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ContentUnavailableView.search(text: text)
                }
            }
        }
        if !results.isEmpty {
            Section {
                ForEach(results) { result in
                    ResultRow(result: result, state: state(of: result), client: model.client,
                              isCurrent: model.player.current?.key == result.key, isPlaying: model.player.isPlaying,
                              play: { play(result) }, menu: { menu(result) })
                    .contextMenu { menu(result) }
                }
            } header: {
                HStack {
                    Text(SearchResult.sourceName(results.first?.source))
                    if isSearching {
                        Spacer()
                        ProgressView()
                    }
                }
            } footer: {
                if let sourceNotice { Text(sourceNotice) }
            }
            .opacity(resultsQuery == request ? 1 : 0.6)
        }
    }

    private func play(_ result: SearchResult) {
        remember(text)
        guard let settling, result.explicit != true else { return model.play(result) }  // similar songs follow, not the other results
        Task {  // at most a moment: the explicit version plays if there is one
            let final = await settling.value ?? []
            model.play(final.first { $0.key == result.key } ?? final.first {
                Names.baseTitle($0.displayTitle) == Names.baseTitle(result.displayTitle) && $0.artists?.first == result.artists?.first
            } ?? result)
        }
    }

    @ViewBuilder
    private func menu(_ result: SearchResult) -> some View {
        Button("Play", systemImage: "play") { play(result) }
        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { model.enqueue(.result(result), next: true) }
        Button("Add to Queue", systemImage: "text.line.last.and.arrowtriangle.forward") { model.enqueue(.result(result), next: false) }
        AddToPlaylistMenu(model: model, songs: [PlaylistSong(result)])
        GoToButtons(album: MusicPage.albumPage(of: result), artists: MusicPage.artistPages(of: result)) { openPage($0) }
        Button("Copy Link", systemImage: "link") { UIPasteboard.general.string = result.url }
        if TrackID.key(for: result.url) == result.key {
            CopyButtons { copy in if model.ask(for: copy, of: result) { play(result) } }
        }
    }

    private func state(of result: SearchResult) -> StateLabel.Kind {
        if let saved = model.savedTrack(for: result) {
            if saved.isSaved { return .saved }
            if let item = model.saving.first(where: { $0.id == saved.id }), model.isDownloading(item.track.key) {
                return .saving(item.fraction)
            }
        }
        if let request = model.request, request.key == result.key, request.failure == nil { return .preparing }
        return .computer
    }

    // MARK: Actions

    /// Runs after typing pauses. A newer query cancels this task, so stale results never replace newer ones.
    private func search(_ text: String) async {
        guard !text.isEmpty, !TrackID.looksLikeLink(text), model.client != nil else {
            isSearching = false
            return
        }
        isSearching = true
        settling = nil
        let asked = request
        // Only typing is waited out, and briefly: a tapped recent search or the Search key goes at once.
        let typing = text != lastText && !recentList.contains { $0.caseInsensitiveCompare(text) == .orderedSame }
        lastText = text
        if typing {
            Diagnostics.log("search: waiting for typing to pause")
            waiting = true
            var waited = 0
            while waited < 300, !submitted, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(25))
                waited += 25
            }
            waiting = false
            submitted = false
        }
        guard !Task.isCancelled else { return Diagnostics.log("search: replaced before sending") }
        async let named = findHits(text)  // side by side with the songs; it takes a few seconds longer
        do {
            Diagnostics.log("search: sending")
            let answer = try await songs(text)
            let found = answer.results
            guard !Task.isCancelled else { return Diagnostics.log("search: replaced by a newer one") }
            Diagnostics.log("search: \(found.count) results")
            results = found
            sourceNotice = answer.notice
            searchNotice = nil
            if answer.more == true {
                settling = Task { try? await model.reach { try await $0.search(text, source: .youtube) }.answer.results }
            }
        } catch {
            guard !Task.isCancelled else { return Diagnostics.log("search: cancelled while sending") }
            results = []
            searchNotice = ServerClient.describe(error)
            Diagnostics.log("search failed: \(searchNotice?.message ?? "")")
        }
        resultsQuery = asked
        isSearching = false
        if let running = settling {
            let final = await running.value ?? []
            guard !Task.isCancelled else { return }
            if !final.isEmpty { results = final }
            settling = nil
        }
        let found = await named
        guard !Task.isCancelled else { return }
        hits = found
        hitsQuery = asked
    }

    /// YouTube Music's songs, or JioSaavn's when YouTube Music has none or can't be searched.
    private func songs(_ text: String) async throws -> SearchAnswer {
        let first: Result<SearchAnswer, Error>
        do {
            let answer = try await model.reach { try await $0.search(text, source: .youtube, quick: true) }.answer
            if !answer.results.isEmpty { return answer }
            first = .success(answer)
        } catch {
            first = .failure(error)
        }
        try Task.checkCancellation()
        if let other = try? await model.reach({ try await $0.search(text, source: .jiosaavn) }).answer, !other.results.isEmpty {
            return other
        }
        return try first.get()
    }

    private func albumCard(_ album: SearchAlbum) -> some View {
        NavigationLink(value: MusicPage.album(title: album.title, artist: album.artist, id: album.id, song: nil, duration: nil)) {
            HStack(spacing: 12) {
                RemoteArtwork(path: album.image, client: model.client, size: 64, cornerRadius: 8)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(album.title)
                            .font(.body.weight(.semibold))
                            .lineLimit(2)
                        if album.explicit == true {
                            Image(systemName: "e.square.fill")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Explicit")
                        }
                    }
                    Text([album.kind ?? "Album", album.artist, album.year].compactMap { $0 }.joined(separator: " · "))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Opens the album")
    }

    /// Nil when the computer is older than 1.5.1 or couldn't look.
    private func findHits(_ text: String) async -> SearchHits? {
        do {
            return try await model.reach { try await $0.searchHits(text) }.answer
        } catch {
            Diagnostics.log("artist search: \(error.localizedDescription)")
            return nil
        }
    }

    private func submit() {
        if isOnlyPlaylist, let playlist {
            path.append(.playlist(id: playlist))
        } else if isImport {
            model.playlists.importing = .link(TrackID.normalizedLink(text))
        } else if isLink {
            model.playLink(text)
        } else if !text.isEmpty {
            remember(text)
            if waiting { submitted = true }
        }
    }

    private func remember(_ item: String) {
        guard !item.isEmpty, !TrackID.looksLikeLink(item) else { return }
        recent = ([item] + recentList.filter { $0.caseInsensitiveCompare(item) != .orderedSame })
            .prefix(8)
            .joined(separator: "\n")
    }
}

/// "Saved on iPhone", "Downloading 40%", "Preparing…" or "Computer required".
struct StateLabel: View {
    enum Kind: Equatable {
        case saved, saving(Double), preparing, computer
    }

    let state: Kind

    var body: some View {
        switch state {
        case .saved:
            Label("Saved on iPhone", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .saving(let fraction):
            Label("Downloading \(Int(fraction * 100))%", systemImage: "arrow.down.circle")
                .foregroundStyle(.secondary)
        case .preparing:
            Label("Preparing…", systemImage: "hourglass")
                .foregroundStyle(.secondary)
        case .computer:
            Label("Computer required", systemImage: "desktopcomputer")
                .foregroundStyle(.secondary)
        }
    }
}

private struct ResultRow<MenuItems: View>: View {
    let result: SearchResult
    let state: StateLabel.Kind
    let client: ServerClient?
    let isCurrent: Bool
    let isPlaying: Bool
    let play: () -> Void
    @ViewBuilder let menu: () -> MenuItems

    var body: some View {
        HStack(spacing: 4) {
            Button(action: play) { label }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityHint("Plays this track")
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            if state == .preparing {
                ProgressView()
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)  // the row already says "Preparing…"
            } else {
                RowMenu(title: result.displayTitle, items: menu)
            }
        }
    }

    private var label: some View {
        HStack(spacing: 12) {
            RemoteArtwork(path: result.artwork, client: client, size: 48, cornerRadius: 6)
                .overlay { if isCurrent { PlayingMark(isPlaying: isPlaying) } }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(result.displayTitle)
                        .font(.body)
                        .rowLineLimit(1)
                    if result.explicit == true {
                        Image(systemName: "e.square.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Explicit")
                    }
                }
                HStack(spacing: 5) {
                    if state == .computer {
                        // Most results: a small sign instead of a third line on every row.
                        Image(systemName: "desktopcomputer")
                            .font(.caption)
                            .accessibilityLabel("Computer required")
                    }
                    Text(subtitle)
                        .rowLineLimit(1)
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                if state != .computer {
                    StateLabel(state: state)
                        .font(.caption)
                        .labelStyle(CompactLabelStyle())
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
    }

    private var subtitle: String {
        var parts: [String] = []
        if let artist = result.artistText { parts.append(artist) }
        if let album = result.album { parts.append(album) }
        if let duration = result.duration, duration > 0 { parts.append(PlaybackScrubber.format(duration)) }
        parts.append(result.sourceName)
        return parts.joined(separator: " · ")
    }
}

/// A small icon and text on one line, for the state under a title.
private struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.accessibilityHidden(true)
            configuration.title
        }
    }
}
