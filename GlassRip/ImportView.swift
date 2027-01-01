import SwiftUI
import UniformTypeIdentifiers

/// Brings playlists over from Spotify: by a public playlist's link, or from the text file TuneMyMusic makes.
struct ImportView: View {
    let model: AppModel
    let start: ImportStart
    let open: (Playlist.ID) -> Void

    private struct Draft: Identifiable {
        let id = UUID()
        var name: String
        var songs: [ListedSong]
        var owner: String?
        var link: String?
        var coverPath: String?
        var total: Int?
    }

    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var drafts: [Draft] = []
    @State private var choosingFile = false
    @State private var isReading = false
    @State private var problem: Notice?

    var body: some View {
        NavigationStack {
            Form {
                if drafts.isEmpty { sources } else { found }
                if let problem { Section { NoticeView(notice: problem) } }
            }
            .navigationTitle("Import Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                if !drafts.isEmpty {
                    ToolbarItem(placement: .confirmationAction) { Button("Add", systemImage: "checkmark", action: add) }
                }
            }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.plainText], allowsMultipleSelection: true) { result in
                switch result {
                case .success(let files): read(files)
                case .failure(let error): problem = Notice(kind: .error, message: "The file couldn't be opened.", detail: error.localizedDescription)
                }
            }
            .task {
                switch start {
                case .choose: break
                case .file(let file): read([file])
                case .link(let given):
                    link = given
                    await readLink()
                }
                #if DEBUG
                if UserDefaults.standard.bool(forKey: "previewAdd"), !drafts.isEmpty {  // as if the check mark was tapped
                    try? await Task.sleep(for: .seconds(1))
                    add()
                }
                #endif
            }
        }
        .interactiveDismissDisabled(!drafts.isEmpty)
    }

    @ViewBuilder
    private var sources: some View {
        Section {
            TextField("Playlist link", text: $link, prompt: Text(verbatim: "https://open.spotify.com/playlist/…"))
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit { Task { await readLink() } }
            Button {
                Task { await readLink() }
            } label: {
                HStack {
                    Label("Import from Spotify", systemImage: "square.and.arrow.down")
                    Spacer()
                    if isReading { ProgressView() }
                }
            }
            .disabled(isReading || link.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("Spotify link")
        } footer: {
            Text("The best way: it keeps the playlist's own name, cover and order. In Spotify, open the playlist's ··· menu, make it public, then choose Share and Copy Link.")
        }
        Section {
            Button("Choose Text File…", systemImage: "doc.text") { choosingFile = true }
            PasteButton(payloadType: String.self) { texts in
                let text = texts.joined(separator: "\n")
                Task { @MainActor in paste(text) }
            }
            .labelStyle(.titleAndIcon)
            .buttonBorderShape(.capsule)
        } header: {
            Text("TuneMyMusic file")
        } footer: {
            Text("On tunemymusic.com, choose Spotify, then your playlists or liked songs, then Export to File and TXT. Each file becomes one playlist. Covers come from each song, and the playlist's from its first four albums.")
        }
    }

    private var found: some View {
        ForEach($drafts) { $draft in
            Section {
                HStack(spacing: 14) {
                    if draft.coverPath != nil {
                        RemoteArtwork(path: draft.coverPath, client: model.client, size: 72, cornerRadius: 8)
                    } else {
                        ArtworkPlaceholder(size: 72).frame(width: 72, height: 72).clipShape(.rect(cornerRadius: 8)).accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        TextField("Name", text: $draft.name)
                            .font(.headline)
                            .submitLabel(.done)
                        Text(songsAndLength(draft.songs.count, draft.songs.compactMap(\.duration).reduce(0, +)))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(draft.songs.prefix(4).enumerated()), id: \.offset) { _, song in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.title).rowLineLimit(1)
                        Text(song.artists.joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary).rowLineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                }
                if draft.songs.count > 4 { Text("and \(draft.songs.count - 4) more").font(.subheadline).foregroundStyle(.secondary) }
            } footer: {
                if let total = draft.total, total > draft.songs.count {
                    Text("Spotify lists \(total) songs here; \(total - draft.songs.count) of them can't be read.")
                } else if draft.id == drafts.last?.id {
                    Text("Your computer finds each song with its cover, then every one is downloaded in Opus. This goes on while GlassRip is open or playing.")
                }
            }
        }
    }

    private func readLink() async {
        let given = link.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !given.isEmpty, !isReading else { return }
        problem = nil
        guard TrackID.isSpotifyPlaylist(given) else {
            problem = Notice(kind: .warning, message: "That isn't a Spotify playlist link. Liked Songs has no link: use the text file for it.")
            return
        }
        isReading = true
        defer { isReading = false }
        do {
            let list = try await model.reach { try await $0.spotifyPlaylist(given) }.answer
            guard !list.songs.isEmpty else {
                problem = Notice(kind: .warning, message: "“\(list.title)” has no songs.")
                return
            }
            drafts = [Draft(name: list.title, songs: list.songs, owner: list.owner, link: list.share, coverPath: list.artwork, total: list.total)]
        } catch {
            problem = ServerClient.describe(error)
        }
    }

    private func read(_ files: [URL]) {
        problem = nil
        var unread: [String] = []
        for file in files {
            let granted = file.startAccessingSecurityScopedResource()
            defer { if granted { file.stopAccessingSecurityScopedResource() } }
            let songs = (try? Data(contentsOf: file)).flatMap { SongList.text(from: $0) }.map { SongList.songs(in: $0) } ?? []
            if songs.isEmpty { unread.append(file.lastPathComponent) } else { drafts.append(Draft(name: SongList.name(ofFile: file.lastPathComponent), songs: songs)) }
        }
        if !unread.isEmpty {
            problem = Notice(kind: .warning, message: "No songs in \(unread.joined(separator: ", ")). Each line should be “Artist - Title”.")
        }
    }

    private func paste(_ text: String) {
        if TrackID.isSpotifyPlaylist(text) {
            link = text.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { await readLink() }
            return
        }
        let songs = SongList.songs(in: text)
        if songs.isEmpty {
            problem = Notice(kind: .warning, message: "There are no songs in what you copied. Each line should be “Artist - Title”.")
        } else {
            problem = nil
            drafts = [Draft(name: "Imported Playlist", songs: songs)]
        }
    }

    private func add() {
        var first: Playlist.ID?
        for draft in drafts.reversed() {  // the newest playlist is listed first
            let name = draft.name.trimmingCharacters(in: .whitespaces)
            first = model.playlists.create(name.isEmpty ? "Imported Playlist" : name, songs: draft.songs.map { PlaylistSong(listed: $0) },
                                           owner: draft.owner, link: draft.link, coverPath: draft.coverPath)
        }
        dismiss()
        if let first { open(first) }
    }
}
