import SwiftUI
import Translation
import UIKit

/// Full-screen player: artwork, lyrics or queue above a fixed set of controls.
struct NowPlayingView: View {
    enum Panel { case artwork, lyrics, queue }

    let model: AppModel
    @State var panel: Panel
    private var player: Player { model.player }
    @State var showSpeed = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openPage) private var openPage
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragOffset: CGFloat = 0
    /// The cover and title move between the artwork and the small header above the lyrics and the queue.
    @Namespace private var pieces
    @State private var confirmDelete = false
    @State private var updateError: Notice?
    /// The quality card opened from the Lossless badge, and the setting opened from that card.
    @State private var qualityCard: AudioQuality?
    @State private var showQualitySettings = false
    /// In the lyrics view the controls step aside after a few seconds of playback, like Apple Music's; a tap brings them back.
    @State private var controlsHidden = false
    @State private var lastTouch = Date.now
    @State private var revealCount = 0
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// The animated artwork clip, once it is on the phone.
    @State private var motion: URL?
    /// Counts changes to how this song's animated artwork is shown.
    @State private var canvasChanges = 0
    /// The clip `motionStill` was made from, and whether it was cut to the cover's shape.
    @State private var motionStillKey: [String] = []
    /// The cover that fills the top of the player.
    @State private var coverStill: MeltingStill?
    /// Behind the lyrics and the queue the animated artwork is blurred unless this is turned off in Settings.
    @AppStorage("blurAnimatedCover") private var blurCanvas = true
    @AppStorage("darkenPlayer") private var darkens = true
    /// The colours of the animated artwork's first frame, for the colour of the text over it.
    @State private var motionStill: MeltingStill?
    /// With the animated artwork full screen: where black text reads better than white.
    @State private var motionReadsBlack = (upper: false, lower: false)

    var body: some View {
        if let track = player.current {
            content(track)
                .foregroundStyle(.ink)
                .tint(.ink)
                .background { backdrop(track) }
                .environment(\.colorScheme, isLight || darkInk ? .light : .dark)
                .task(id: motionKey) {
                    if motionStillKey != motionKey { (motionStill, motionReadsBlack) = (nil, (false, false)) }
                    motionStillKey = motionKey
                    guard let url = motion else { return }
                    let still = await MeltingStill.frame(of: url, aspect: canvasIsCover ? 1 : 0.75)
                    if !Task.isCancelled { motionStill = still }
                    guard !canvasIsCover else { return }
                    let black = await ArtFlow.blackReadsBetter(over: url)
                    if !Task.isCancelled { motionReadsBlack = black }
                }
                .overlay { qualityOverlay }
                .sheet(isPresented: $showQualitySettings) {
                    AudioQualitySettingsView(codecs: model.losslessCodecs, quality: player.shownQuality)
                        .preferredColorScheme(.dark)
                }
                .onChange(of: track.id) { qualityCard = nil }
                #if DEBUG
                .onAppear { showQualitySettings = UserDefaults.standard.bool(forKey: "previewAudioQuality") }
                #endif
                .task(id: [track.id, track.motionURL?.path ?? "", "\(canvasChanges)"]) { await findMotion(for: track) }
                .onChange(of: "\(track.id) \(shown)", initial: true) { model.restoreDetails(of: track) }
                .task(id: track.artworkURL) { await loadCover(track.artworkURL) }
                .offset(y: dragOffset)
                .presentationBackground(.clear)
                .preferredColorScheme(statusIsDark ? .light : .dark)  // the status bar
                .accessibilityAction(.escape) { dismiss() }
                .task(id: autoHideKey) { await autoHide() }
                .sheet(isPresented: $showSpeed) {
                    PlaybackSpeedSheet(player: player)
                        .preferredColorScheme(.dark)
                }
                .confirmationDialog("Delete “\(track.title)”?", isPresented: $confirmDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) { model.delete(track) }
                } message: {
                    Text("This removes the audio file and its saved artwork, metadata and lyrics from this iPhone.")
                }
                .modifier(CopyAlert(model: model))
                .modifier(NewPlaylistAlert(model: model))
                .alert("Couldn't Update Details", isPresented: Binding(get: { updateError != nil },
                                                                       set: { if !$0 { updateError = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text([updateError?.message, updateError?.detail].compactMap { $0 }.joined(separator: "\n\n"))
                }
        } else {
            Color.clear
                .presentationBackground(.clear)
                .onAppear { dismiss() }
        }
    }

    private func backdrop(_ track: Track) -> some View {
        ZStack {
            // Not `isLight`, which follows the panel: behind an animated cover the backdrop would still be dark when the
            // lyrics open, and flash dark under their black text while it worked out light colours.
            ArtworkBackdrop(url: track.artworkURL, light: backgroundMotion == nil && coverStill?.isLight == true)
            if let coverClip, shown == .artwork {
                // The canvas in the cover's place, its colours flowing on above and below it as it plays.
                MeltingArt(still: motionStill, video: coverClip, videoIsSquare: true, isPlaying: player.isPlaying,
                           drop: MeltingArt.statusBar, room: 408, darkens: darkens)
                    .transition(.opacity)
            } else if fillsTop, shown == .artwork, backgroundMotion == nil {
                // The cover goes from edge to edge, and its bottom colours flow down the whole player.
                MeltingArt(still: coverStill, drop: MeltingArt.statusBar, room: 408, darkens: darkens, shadesTop: !statusIsDark)  // room for the title and controls
                    .compositingGroup()  // fades as one picture: layer by layer, the top comes in brighter than the rest
                    .transition(.opacity)
            }
            if let backgroundMotion {
                // Animated artwork fills the whole screen, behind every panel. The same video stays in place when the
                // panel changes; only what lies over it does.
                ZStack {
                    MotionArtworkView(url: backgroundMotion, isPlaying: player.isPlaying)
                    if shown == .artwork {
                        if darkens { LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .clear, location: 0.4),
                                               .init(color: .black.opacity(0.35), location: 0.62),
                                               .init(color: .black.opacity(0.7), location: 1)],
                                       startPoint: .top, endPoint: .bottom) }
                    } else {
                        if blurCanvas { Rectangle().fill(.thinMaterial) }
                        Color.black.opacity(blurCanvas ? 0.2 : 0.45)
                    }
                }
                .accessibilityHidden(true)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: shown)
        .clipShape(.rect(cornerRadius: min(dragOffset, 55), style: .continuous))  // like the screen's corners while it is pulled down
        .ignoresSafeArea()
    }

    /// Lyrics fall back to the artwork for a track without any, and come back with the next one that has them.
    private var shown: Panel {
        panel == .lyrics && player.current?.mayHaveLyrics != true ? .artwork : panel
    }

    private func content(_ track: Track) -> some View {
        VStack(spacing: 0) {
            Button { dismiss() } label: {
                Capsule().fill(.ink.opacity(0.35))
                    .frame(width: 60, height: 4)
                    .padding(.top, 7)
                    .frame(maxWidth: .infinity, minHeight: 33, alignment: .top)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close player")
            .simultaneousGesture(dismissDrag)

            GeometryReader { geometry in
                if geometry.size.width > geometry.size.height {
                    HStack(spacing: 28) {
                        upper(track)
                        VStack(spacing: 0) {
                            if shown == .artwork { titleRow(track).morphing("title", in: pieces, properties: .position, anchor: .leading) }
                            controls(track)
                        }
                    }
                } else {
                    VStack(spacing: 0) {
                        upper(track)
                        if shown == .artwork {
                            titleRow(track)
                                .morphing("title", in: pieces, properties: .position, anchor: .leading)
                                .padding(.bottom, 21)
                        }
                        controls(track)
                    }
                }
            }
            .padding(.horizontal, 32)
        }
    }

    // MARK: Upper part

    @ViewBuilder
    private func upper(_ track: Track) -> some View {
        switch shown {
        case .artwork:
            if fillsTop {
                Color.clear  // the cover fills the top of the player behind everything
                    .contentShape(Rectangle())
                    .gesture(dismissDrag)
                    .accessibilityHidden(true)
            } else {
                GeometryReader { geometry in
                    // The artwork reaches slightly past the controls, as wide as the space allows.
                    let side = max(0, min(geometry.size.width + 15, geometry.size.height - 36))
                    ArtworkView(url: track.artworkURL, size: side, cornerRadius: 9, morph: pieces)
                        .shadow(color: .black.opacity(0.35), radius: 24, y: 12)
                        .scaleEffect(player.isPlaying ? 1 : 0.8)
                        .animation(reduceMotion ? nil : .spring(duration: 0.45, bounce: 0.25), value: player.isPlaying)
                        .position(x: geometry.size.width / 2, y: side / 2)
                }
                .contentShape(Rectangle())
                .gesture(dismissDrag)
            }
        case .lyrics:
            VStack(spacing: 12) {
                compactHeader(track)
                LyricsPanel(track: track, player: player, controlsHidden: hideControls, onTouch: touched,
                            switchSource: { await model.switchLyrics(of: track) }).id(track.id)
            }
        case .queue:
            VStack(spacing: 12) {
                compactHeader(track)
                QueuePanel(model: model)
            }
        }
    }

    private func compactHeader(_ track: Track) -> some View {
        HStack(spacing: 12) {
            Button { show(.artwork) } label: {
                ArtworkView(url: track.artworkURL, size: 72, cornerRadius: 8, morph: pieces)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show artwork")
            titleRow(track)
                .morphing("title", in: pieces, properties: .position, anchor: .leading)
        }
    }

    private func titleRow(_ track: Track) -> some View {
        HStack(spacing: 5) {
            VStack(alignment: .leading, spacing: -1) {
                // The title opens the album and the artist's name the artist, as in Apple Music.
                pageLink(MusicPage.albumPage(of: track), hint: "Opens the album") {
                    HStack(spacing: 5) {
                        MarqueeText(text: track.title)
                            .font(shown == .artwork ? .title3.weight(.semibold) : .headline)
                            .id(track.id)
                        if track.info.explicit == true {
                            Image(systemName: "e.square.fill")
                                .font(shown == .artwork ? .callout : .subheadline)
                                .foregroundStyle(.ink.opacity(0.65))
                                .accessibilityLabel("Explicit")
                        }
                    }
                }
                if let artist = track.artist {
                    artistLink(MusicPage.artistPages(of: track)) {
                        Text(artist)
                            .font(shown == .artwork ? .title3 : .callout)
                            .foregroundStyle(.ink.opacity(0.55))
                    }
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)

            HStack(spacing: 5) {
                FavoriteButton(track: track)
                moreMenu(track)
            }
            .padding(.trailing, -6)  // the symbols, not their touch areas, line up with the seek bar's end
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    /// A button to `page`, or just the label when there is no page to open.
    @ViewBuilder
    private func pageLink<Content: View>(_ page: MusicPage?, hint: String, @ViewBuilder label: () -> Content) -> some View {
        let content = label()
        if let page {
            Button { openPage(page) } label: { content.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityHint(hint)
        } else {
            content
        }
    }

    /// The artist's page; with several artists, a menu of them.
    @ViewBuilder
    private func artistLink<Content: View>(_ artists: [MusicPage], @ViewBuilder label: () -> Content) -> some View {
        let content = label()
        if artists.count > 1 {
            Menu {
                ForEach(artists, id: \.self) { artist in
                    Button(artist.name) { openPage(artist) }
                }
            } label: {
                content.contentShape(Rectangle())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .accessibilityHint("Opens an artist")
        } else {
            pageLink(artists.first, hint: "Opens the artist") { content }
        }
    }

    /// The quality card over a dimmed player. The dimming fades by itself and covers the whole screen at once;
    /// only the card scales in.
    private var qualityOverlay: some View {
        ZStack {
            if qualityCard != nil {
                Color.black.opacity(0.42)
                    .ignoresSafeArea()
                    .contentShape(.rect)
                    .onTapGesture { closeQualityCard() }
                    .accessibilityHidden(true)
                    .transition(.opacity)
            }
            if let quality = qualityCard {
                AudioQualityCard(quality: quality) {
                    qualityCard = nil
                    showQualitySettings = true
                } close: {
                    closeQualityCard()
                }
                .transition(.scale(scale: 0.94).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.22), value: qualityCard != nil)
    }

    private func closeQualityCard() {
        qualityCard = nil
    }

    private func copyToggle(_ copy: LosslessPolicy.Copy, _ name: String, _ icon: Image, _ track: Track) -> some View {
        let chosen = LosslessPolicy.copy(for: track.key), plays = copy.matches(track.info.audioQuality)
        // A song nothing was chosen for plays in Dolby Atmos when the music folder has it. A saved song shows what its file is, except while it is changing.
        let isOn = track.isSaved ? (model.copySwitching == track.key ? chosen == copy : plays)
            : chosen == copy || (chosen == nil && plays && copy == .atmos)
        return Toggle(isOn: Binding(get: { isOn }, set: { model.setCopy($0 ? copy : .ordinary, for: track) })) {
            Label { Text(name) } icon: { icon }
            if model.copySwitching == track.key, isOn || (chosen == .ordinary && plays) { Text("Switching…") }
        }
    }

    private func moreMenu(_ track: Track) -> some View {
        Menu {
            Section {
                if !track.isSaved {
                    if model.isDownloading(track.key) {
                        Button { model.cancelDownload(track.key) } label: {
                            Label("Cancel Download", systemImage: "xmark.circle")
                            Text("Downloading \(Int((model.savingItem(forKey: track.key)?.fraction ?? 0) * 100))%")
                        }
                    } else if model.canDownload(track) {
                        Button("Download", systemImage: "arrow.down.circle") { model.download(track) }
                    }
                }
                AddToPlaylistMenu(model: model, songs: [PlaylistSong(track)])
                if model.canChooseCopy(track) {
                    copyToggle(.lossless, "Lossless", LosslessIcon.menu, track)
                    copyToggle(.atmos, "Dolby Atmos", LosslessIcon.atmos, track)
                }
                Button { showSpeed = true } label: {
                    Label("Playback Speed", systemImage: "gauge.with.dots.needle.50percent")
                    Text(player.speed == 1 ? "Normal" : "\(Player.speedText(player.speed))×")
                }
                if track.isSaved || model.savingItem(forKey: track.key) != nil {  // streamed songs too
                    Button(model.updateProgress == nil ? "Update Details" : "Updating…", systemImage: "arrow.clockwise") {
                        Task {
                            if track.isSaved {
                                await model.updateDetails(of: [track])
                            } else {
                                await model.updateStreamDetails(of: track)
                            }
                            // The Library and Settings show this notice, but both are behind the player.
                            if let notice = model.updateNotice, notice.kind == .error { updateError = notice }
                        }
                    }
                    .disabled(model.updateProgress != nil)
                }
                if track.motionURL != nil { canvasMenu(track) }
                // Last, because nothing in these names hangs below the line: a "y" or "p" there makes the menu look tighter at the bottom.
                GoToButtons(album: MusicPage.albumPage(of: track), artists: MusicPage.artistPages(of: track)) { openPage($0) }
            }
            if track.isSaved {
                Button("Delete", systemImage: "trash", role: .destructive) { confirmDelete = true }
            }
            if let status = statusLine { Section { Text(status) } }
        } label: {
            Image(systemName: "ellipsis")
                .font(.title3.weight(.semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .menuOrder(.fixed)  // the status line stays last
        .accessibilityLabel("More")
    }

    private func canvasMenu(_ track: Track) -> some View {
        Menu {
            Picker("Canvas", selection: Binding(get: { CanvasPolicy.mode(of: track) }, set: { mode in
                CanvasPolicy.setMode(mode, for: track)
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.4)) { canvasChanges += 1 }
                player.artworkChanged()
            })) {
                Label { Text("Show Canvas") } icon: { CanvasIcon.show }.tag(CanvasPolicy.Mode.full)
                Label { Text("Remove Canvas") } icon: { CanvasIcon.remove }.tag(CanvasPolicy.Mode.hidden)
                Label { Text("Canvas as Cover") } icon: { CanvasIcon.cover }.tag(CanvasPolicy.Mode.cover)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Label { Text("Canvas") } icon: { CanvasIcon.phone }
        }
    }

    /// "Opus · 77 kbps": one small line at the end of the More menu. Hidden for Lossless songs.
    private var statusLine: String? {
        // Lossless songs show their format in the quality card, not here.
        player.shownQuality?.badge == nil ? player.formatText : nil
    }

    // MARK: Controls

    private func controls(_ track: Track) -> some View {
        VStack(spacing: 0) {
            if let failure = player.failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.ink)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.red.opacity(0.35), in: .rect(cornerRadius: 12))
                    .padding(.bottom, 12)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Failed. " + failure)
            }
            PlaybackScrubber(player: player, qualityShown: qualityCard != nil) { quality in
                qualityCard = quality
            }
            HStack(spacing: 0) {
                transport("Previous track", "backward.fill", size: 30, action: player.previous)
                if player.failure != nil {
                    transport("Try Again", "arrow.clockwise", size: 42, action: player.resume)
                } else {
                    transport(player.isPlaying ? "Pause" : "Play", player.isPlaying ? "pause.fill" : "play.fill",
                              size: 50, value: model.playbackState, action: player.togglePlayPause)
                }
                transport("Next track", "forward.fill", size: 30, action: player.next)
                    .disabled(!player.hasNext)
                    .opacity(player.hasNext ? 1 : 0.35)
            }
            .padding(.horizontal, 4)
            .padding(.top, 24)
            .padding(.bottom, 37)
            VStack(spacing: 0) {
                VolumeBar()
                HStack(spacing: 0) {
                    panelButton("Lyrics", "quote.bubble", .lyrics)
                        .disabled(!track.mayHaveLyrics)
                        .opacity(track.mayHaveLyrics ? 1 : 0.35)
                        .accessibilityValue(track.mayHaveLyrics ? "" : "Not available for this track")
                    AudioDeviceButton()
                    panelButton("Queue", "list.bullet", .queue)
                }
                .padding(.horizontal, -6)
                .padding(.top, 15)
                .padding(.bottom, 14)
            }
            .environment(\.colorScheme, isLight || darkInkBelow ? .light : .dark)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .frame(height: hideControls ? 0 : nil, alignment: .top)
        .clipped()
        .opacity(hideControls ? 0 : 1)
        .allowsHitTesting(!hideControls)
        .accessibilityHidden(hideControls)
        .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { _ in lastTouch = .now })
    }

    // MARK: Animated artwork

    /// The animated artwork behind the player; not in landscape, where the player is a short strip.
    private var backgroundMotion: URL? {
        verticalSizeClass != .compact && !canvasIsCover ? motion : nil
    }

    /// A white cover: the player is white, with black text.
    private var isLight: Bool { backgroundMotion == nil && (coverClip == nil || shown != .artwork) && coverStill?.isLight == true }

    /// The clock and its neighbours are black: over a white player, and over a cover whose top is light all the way.
    private var statusIsDark: Bool {
        isLight || (shown == .artwork && fillsTop && backgroundMotion == nil && coverClip == nil && coverStill?.topReadsBlack == true)
    }

    /// With the bottom of the player not darkened, its text and controls turn black over colours too light for
    /// white. Only beside the artwork: the lyrics and the queue have their own dark background. The status bar,
    /// over the top of the cover, stays as it is.
    private var darkInk: Bool {
        guard !darkens, shown == .artwork, fillsTop else { return false }
        if backgroundMotion != nil { return motionReadsBlack.upper }
        return (coverClip == nil ? coverStill : motionStill)?.readsBlack == true
    }

    /// The same for the volume bar and the buttons under it, which a full-screen clip can have on another colour.
    private var darkInkBelow: Bool {
        guard !darkens, shown == .artwork, fillsTop, backgroundMotion != nil else { return darkInk }
        return motionReadsBlack.lower
    }

    /// Covers fill the top of the player, except in landscape.
    private var fillsTop: Bool { verticalSizeClass != .compact }

    private var canvasIsCover: Bool { player.current.map { CanvasPolicy.mode(of: $0) == .cover } ?? false }

    /// The clip shown in the cover's place, once its first colours are known.
    private var coverClip: URL? { fillsTop && canvasIsCover && motionStill != nil && motionStillKey == motionKey ? motion : nil }
    private var motionKey: [String] { [motion?.path ?? "", "\(canvasIsCover)"] }

    private func loadCover(_ url: URL?) async {
        guard let url else { return coverStill = nil }
        let image = await Task.detached(priority: .userInitiated) { ArtworkView.read(url, pixels: 1300) }.value
        guard !Task.isCancelled else { return }
        guard let image else { return coverStill = nil }
        let still = await MeltingStill.make(image)
        guard !Task.isCancelled else { return }
        coverStill = still
        guard let track = player.current, track.artworkURL == url, track.info.explicit == true, let album = track.album,
              let artist = track.info.albumArtist ?? track.info.artists?.first ?? track.artist,
              let clean = await CleanCover.find(like: image, album: album, artist: artist, client: model.client),
              !Task.isCancelled else { return }
        let better = await MeltingStill.make(image, clean: clean)
        if !Task.isCancelled { coverStill = better }
    }

    /// The clip can arrive shortly after a streamed song is saved, so keep looking for a few minutes.
    private func findMotion(for track: Track) async {
        guard !CanvasPolicy.isHidden(track) else { return motion = nil }
        let url = Library.motionURL(for: track.audioURL)
        motion = track.motionURL
        Diagnostics.log("animated artwork for \(track.fileName): \(motion == nil ? "not yet" : "found")")
        var tries = 0
        while motion == nil, tries < 60, !Task.isCancelled {
            if Library.exists(url) {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.6)) { motion = url }
                return
            }
            try? await Task.sleep(for: .seconds(3))
            tries += 1
        }
    }

    // MARK: Hiding the controls

    private var hideControls: Bool { controlsHidden && shown == .lyrics }

    /// Changes whenever hiding should start over; -1 while the controls must stay.
    private var autoHideKey: Int {
        let mode = UserDefaults.standard.string(forKey: "previewControls")  // screenshot workflow
        let allowed = shown == .lyrics && player.isPlaying && player.failure == nil && !showSpeed && !voiceOver
            && mode != "shown"
        return allowed ? revealCount : -1
    }

    private func autoHide() async {
        if UserDefaults.standard.string(forKey: "previewControls") == "hidden", shown == .lyrics {
            controlsHidden = true
            return
        }
        guard autoHideKey >= 0 else {
            if controlsHidden { withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { controlsHidden = false } }
            return
        }
        lastTouch = .now
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(1))
            if Date.now.timeIntervalSince(lastTouch) > 4, !player.isScrubbing, !Task.isCancelled {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.45)) { controlsHidden = true }
                return
            }
        }
    }

    private func touched() {
        lastTouch = .now
        guard controlsHidden else { return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { controlsHidden = false }
        revealCount += 1
    }

    private func transport(_ label: String, _ symbol: String, size: CGFloat, value: String = "",
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size))
                .contentTransition(.symbolEffect(.replace))
                .frame(maxWidth: .infinity, minHeight: 64)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private func panelButton(_ label: String, _ symbol: String, _ target: Panel) -> some View {
        let active = shown == target
        return Button { show(active ? .artwork : target) } label: {
            Image(systemName: active && target == .lyrics ? "quote.bubble.fill" : symbol)
                .font(.title3.weight(.medium))
                .foregroundStyle(active ? Color.paper.opacity(0.75) : Color.ink.opacity(0.65))
                .frame(width: 38, height: 38)
                .background(.ink.opacity(active ? 0.65 : 0), in: .circle)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private func show(_ target: Panel) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { panel = target }
    }

    private var dismissDrag: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { dragOffset = max(0, $0.translation.height) }
            .onEnded { drag in
                if drag.translation.height > 140 || drag.predictedEndTranslation.height > 400 {
                    dismiss()
                } else {
                    withAnimation(.spring(duration: 0.3)) { dragOffset = 0 }
                }
            }
    }
}

// MARK: - Favorites

/// Favorites are audio file names, one per line, in UserDefaults.
enum Favorites {
    static let key = "favorites"
    static func contains(_ track: Track, in stored: String) -> Bool {
        stored.components(separatedBy: "\n").contains(track.fileName)
    }
    static func toggled(_ track: Track, in stored: String) -> String {
        var names = stored.components(separatedBy: "\n").filter { !$0.isEmpty }
        if let index = names.firstIndex(of: track.fileName) { names.remove(at: index) } else { names.append(track.fileName) }
        return names.joined(separator: "\n")
    }
}

private struct FavoriteButton: View {
    let track: Track
    @AppStorage(Favorites.key) private var favorites = ""

    var body: some View {
        let isFavorite = Favorites.contains(track, in: favorites)
        Button { favorites = Favorites.toggled(track, in: favorites) } label: {
            Image(systemName: isFavorite ? "star.fill" : "star")
                .font(.title3.weight(.medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Favorite")
        .accessibilityAddTraits(isFavorite ? .isSelected : [])
    }
}

// MARK: - Backdrop

/// The cover's own colors, blended across the screen as in Apple Music and dark enough to keep white text readable,
/// or light enough for black text.
private struct ArtworkBackdrop: View {
    let url: URL?
    let light: Bool
    @State private var colors = Self.plain
    private static let plain = [Color](repeating: Color(hue: 0.6, saturation: 0.2, brightness: 0.2), count: 9)
    private static let points: [SIMD2<Float>] = [[0, 0], [0.5, 0], [1, 0],
                                                 [0, 0.5], [0.5, 0.5], [1, 0.5],
                                                 [0, 1], [0.5, 1], [1, 1]]

    var body: some View {
        MeshGradient(width: 3, height: 3, points: Self.points, colors: colors)
            .animation(.easeInOut(duration: 0.5), value: colors)
            .task(id: [url?.path ?? "", "\(light)"]) {
                guard let url else { return colors = Self.plain }
                let light = light
                let found = await Task.detached(priority: .userInitiated) { Self.palette(url, light: light) }.value
                if !Task.isCancelled { colors = found ?? Self.plain }
            }
    }

    /// The cover shrunk to three by three colors, from the top left.
    private nonisolated static func palette(_ url: URL, light: Bool) -> [Color]? {
        guard let image = ArtworkView.read(url, pixels: 48)?.cgImage else { return nil }
        // Twelve columns, of which the outer two and a middle one are used: the sides keep the cover's own edges.
        var pixels = [UInt8](repeating: 0, count: 144)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 12, height: 3, bitsPerComponent: 8, bytesPerRow: 48,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 12, height: 3))
            return true
        }
        guard drawn else { return nil }
        return (0..<9).map { index -> Color in
            let start = ((index / 3) * 12 + [0, 5, 11][index % 3]) * 4
            var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0
            UIColor(red: CGFloat(pixels[start]) / 255, green: CGFloat(pixels[start + 1]) / 255,
                    blue: CGFloat(pixels[start + 2]) / 255, alpha: 1)
                .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)
            if light { return Color(hue: hue, saturation: min(saturation, 0.3), brightness: max(brightness, 0.95)) }
            // Black stays black: nothing is lifted. Greys are darkened further, or they wash the screen out.
            let dim = brightness * (saturation < 0.15 ? 0.3 : 0.6)
            return Color(hue: hue, saturation: min(saturation, 0.75), brightness: min(dim, 0.36))
        }
    }
}

// MARK: - Queue

private struct QueuePanel: View {
    let model: AppModel
    @AppStorage(AppModel.autoplayKey) private var autoplay = true
    private var player: Player { model.player }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    Text("Queue")
                        .font(.headline)
                        .padding(.vertical, 6)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(played) { track in
                        row(track)
                    }
                    if !model.queued.isEmpty {
                        header("Playing Next")
                        ForEach(model.queued, id: \.self) { song in
                            queuedRow(song)
                        }
                    }
                    ForEach(coming) { track in
                        row(track)
                    }
                    if !model.upNext.isEmpty {
                        header("Up Next")
                        ForEach(model.upNext) { result in
                            resultRow(result) { model.play(result, in: model.upNext) }
                        }
                    }
                    autoplayHeader
                    ForEach(model.autoplay) { result in
                        resultRow(result) { model.playAutoplay(result) }
                    }
                }
            }
            .scrollIndicators(.hidden)
            .onAppear { proxy.scrollTo(player.current?.id, anchor: .center) }
        }
        .frame(maxHeight: .infinity)
    }

    /// The queue up to and including the song playing, and what follows it.
    private var played: [Track] {
        let end = player.queue.firstIndex { player.isCurrent($0) }.map { $0 + 1 } ?? player.queue.count
        return Array(player.queue.prefix(end))
    }

    private var coming: [Track] {
        Array(player.queue.dropFirst(played.count))
    }

    private func header(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .padding(.vertical, 6)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func queuedRow(_ song: QueuedSong) -> some View {
        switch song {
        case .saved(let track):
            Button { model.playQueuedNow(song) } label: { queueLabel(title: track.title, artist: track.artist) {
                ArtworkView(url: track.artworkURL, size: 44, cornerRadius: 6)
            } }
            .buttonStyle(.plain)
        case .result(let result):
            Button { model.playQueuedNow(song) } label: { queueLabel(title: result.displayTitle, artist: result.artistText) {
                RemoteArtwork(path: result.artwork, client: model.client, size: 44, cornerRadius: 6)
            } }
            .buttonStyle(.plain)
        }
    }

    private func queueLabel<Art: View>(title: String, artist: String?, @ViewBuilder art: () -> Art) -> some View {
        HStack(spacing: 12) {
            art()
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.body)
                if let artist {
                    Text(artist).font(.subheadline).foregroundStyle(.ink.opacity(0.65))
                }
            }
            .rowLineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }

    private var autoplayHeader: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("Autoplay").font(.headline)
                Text(autoplay ? "Similar songs play next" : "Off").font(.subheadline).foregroundStyle(.ink.opacity(0.65))
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Toggle("Autoplay", systemImage: "infinity", isOn: $autoplay)
                .labelStyle(.iconOnly)
                .toggleStyle(.button)
                .frame(minWidth: 44, minHeight: 44)
                .onChange(of: autoplay) { model.autoplayChanged() }
        }
        .padding(.vertical, 6)
    }

    private func resultRow(_ result: SearchResult, play: @escaping () -> Void) -> some View {
        Button(action: play) {
            HStack(spacing: 12) {
                RemoteArtwork(path: result.artwork, client: model.client, size: 44, cornerRadius: 6)
                VStack(alignment: .leading, spacing: 1) {
                    Text(result.displayTitle).font(.body)
                    if let artist = result.artistText {
                        Text(artist).font(.subheadline).foregroundStyle(.ink.opacity(0.65))
                    }
                }
                .rowLineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ track: Track) -> some View {
        let isCurrent = player.isCurrent(track)
        return Button { if !isCurrent { player.play(track) } } label: {
            HStack(spacing: 12) {
                ArtworkView(url: track.artworkURL, size: 44, cornerRadius: 6)
                VStack(alignment: .leading, spacing: 1) {
                    Text(track.title).font(.body)
                    if let artist = track.artist {
                        Text(artist).font(.subheadline).foregroundStyle(.ink.opacity(0.65))
                    }
                }
                .rowLineLimit(1)
                Spacer(minLength: 0)
                if isCurrent { Image(systemName: "speaker.wave.2.fill").font(.footnote).accessibilityHidden(true) }
            }
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }
}

// MARK: - Lyrics

private struct LyricsPanel: View {
    let track: Track
    let player: Player
    let controlsHidden: Bool
    let onTouch: () -> Void
    /// Takes the next source's lyrics; returns what to say when it didn't.
    let switchSource: () async -> String?
    @State private var switching = false
    @State private var switchNote: String?
    @State private var lines: [LyricLine] = []
    @State private var lastUserScroll = Date.distantPast
    @State private var language: LyricsLanguage?
    @State private var readings: [String: [Pronunciation.Word]] = [:]
    @State private var translations: [String: String] = [:]
    /// Each line's language, for lines not already in the phone's language: a song can mix several.
    @State private var lineLanguages: [String: String] = [:]
    /// The languages the phone can translate, most lines first; those it can't; packs still to download.
    @State private var translatable: [String] = []
    @State private var untranslatable: [String] = []
    @State private var missingPacks: [String] = []
    /// Languages still to translate in this round, one session each.
    @State private var queue: [String] = []
    @State private var canTranslate = false
    /// The language pack is on the phone, or the person asked for it: only then may iOS offer the download.
    @State private var translationReady = false
    @State private var configuration: TranslationSession.Configuration?
    @State private var translationNote: String?
    /// The translation came with the lyrics, written by people, so the iPhone doesn't make its own.
    @State private var writtenByPeople = false
    @AppStorage("lyricsTranslation") private var showTranslation = false
    @AppStorage("lyricsPronunciation") private var showPronunciation = false

    /// The player's own margin.
    private static let margin: CGFloat = 32

    private var canPronounce: Bool { !readings.isEmpty && !lines.isEmpty }
    private var translating: Bool { canTranslate && showTranslation }
    private var layoutKey: Int {
        var hasher = Hasher()
        hasher.combine(controlsHidden)
        hasher.combine(translating)
        hasher.combine(showPronunciation)
        hasher.combine(translations.count)
        hasher.combine(readings.count)
        return hasher.finalize()
    }

    /// Changes when Update Details rewrites the lyrics file, which keeps its name, or adds a translation.
    private var lyricsVersion: String {
        guard let url = track.lrcURL else { return "" }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let translated = (track.info.translations ?? [:]).values.reduce(0) { $0 + $1.count }
        return url.path + "@\(modified?.timeIntervalSince1970 ?? 0)+\(translated)"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !lines.isEmpty {
                        SyncedLyrics(lines: lines, player: player, proxy: proxy, lastUserScroll: $lastUserScroll,
                                     readings: canPronounce && showPronunciation ? readings : nil,
                                     translations: translating ? translations : [:],
                                     rightToLeft: language?.isRightToLeft == true, layoutKey: layoutKey)
                        translationStatus
                        syncedSource
                        Color.clear.frame(height: 220)  // the last lines can also reach the top
                    } else if track.detailsPending {
                        ProgressView("Finding lyrics…")
                            .frame(maxWidth: .infinity)
                            .padding(.top, 60)
                    } else {
                        ContentUnavailableView(
                            "Lyrics unavailable", systemImage: "quote.bubble",
                            description: Text(track.info.instrumental == true
                                              ? "This track is listed as instrumental."
                                              : "No lyrics were found for this track."))
                    }
                }
                .padding(.vertical, 24)
                .padding(.horizontal, Self.margin)
                .padding(.bottom, canTranslate || canPronounce ? 40 : 0)  // room for the round button
            }
            .scrollIndicators(.hidden)
            .mask {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.06),
                                       .init(color: .black, location: canTranslate || canPronounce ? 0.8 : 0.9),
                                       .init(color: .clear, location: 1)],
                               startPoint: .top, endPoint: .bottom)
            }
            .padding(.horizontal, -Self.margin)  // as wide as the screen, so soft letters aren't cut at the sides
            .onScrollPhaseChange { _, phase in
                if phase == .interacting || phase == .tracking || phase == .decelerating {
                    lastUserScroll = .now  // pause auto-scrolling while the user reads
                    onTouch()
                }
            }
        }
        .simultaneousGesture(TapGesture().onEnded { onTouch() })
        .overlay(alignment: .bottomLeading) {
            if (canTranslate || canPronounce) && !controlsHidden {  // it steps aside with the controls
                LyricsOptionsButton(canTranslate: canTranslate, canPronounce: canPronounce,
                                    showTranslation: $showTranslation, showPronunciation: $showPronunciation)
                    .offset(x: -4, y: 4)
            }
        }
        .frame(maxHeight: .infinity)
        .task(id: lyricsVersion) { await load() }
        .onChange(of: showTranslation) { _, isOn in
            if isOn { translationReady = true; startTranslation() }
        }
        .translationTask(configuration) { session in await translate(with: session) }
    }

    @ViewBuilder
    private var translationStatus: some View {
        if translating {
            if let translationNote {
                Text(translationNote).font(.footnote).foregroundStyle(.ink.opacity(0.75))
            } else if !translationReady {
                Button("Download \(LyricsTranslations.names(missingPacks)) and Translate") { translationReady = true; startTranslation() }
                    .font(.footnote.weight(.semibold))
            } else if writtenByPeople {
                Text("Translated by people").font(.caption).foregroundStyle(.ink.opacity(0.65))
            } else if !translations.isEmpty {
                Text(untranslatable.isEmpty ? "Translated on this iPhone"
                     : "Translated on this iPhone. Lines in \(LyricsTranslations.names(untranslatable)) can't be translated here.")
                    .font(.caption).foregroundStyle(.ink.opacity(0.65))
            }
        }
    }

    private func load() async {
        var text = ""
        #if DEBUG
        let preview = UserDefaults.standard.bool(forKey: "previewKoreanLyrics")
        if preview { text = LyricsTranslations.previewLRC }
        #endif
        if text.isEmpty, let url = track.lrcURL, let saved = try? String(contentsOf: url, encoding: .utf8) { text = saved }
        let parsed = LRCParser.parse(text)
        let timed = Set(parsed.map(\.time)).count > 1  // every line at 0:00 isn't synced
        lines = timed || parsed.count == 1 ? LRCParser.display(parsed) : []
        let written = LyricsTranslations.written(track.info.translations, for: lines)
        writtenByPeople = !written.isEmpty
        translations = written  // the lyrics may have been replaced
        translationNote = nil
        queue = []
        translatable = []
        canTranslate = false
        let texts = lines.map(\.text)
        readings = [:]
        // Away from the main thread: telling the languages apart takes long enough to hold up the opening.
        let began = Date.now
        let (whole, perLine, found) = await Task.detached(priority: .userInitiated) {
            let whole = LyricsLanguage.detect(texts.joined(separator: "\n"))
            // Each line in its own language: a Japanese song with English lines, or Hindi, Punjabi and English.
            let perLine = LyricsLanguage.perLine(texts)
            var found: [String: [Pronunciation.Word]] = [:]
            for (line, code) in perLine {
                if let spoken = LyricsLanguage(rawValue: code), spoken.hasPronunciation {
                    found[line] = Pronunciation.words(in: line, language: spoken)
                }
            }
            return (whole, perLine, found)
        }.value
        guard !Task.isCancelled else { return }
        Diagnostics.log("lyrics: \(texts.count) lines read in \(Int(Date.now.timeIntervalSince(began) * 1000)) ms")
        language = whole
        readings = found
        #if DEBUG
        if preview {
            canTranslate = true
            translationReady = true
            translations = LyricsTranslations.previewTranslations
            return
        }
        #endif
        if writtenByPeople {
            canTranslate = true
            translationReady = true
        }
        let own = LyricsTranslations.target.languageCode?.identifier
        // Lines already in the phone's language stay. People often leave the adlibs out: the iPhone adds those.
        var foreign = writtenByPeople ? [:] : perLine.filter { String($0.value.prefix(2)) != own }
        let adlibs = lines.filter { !LRCParser.isFiller($0.backgroundText) && written[LyricsTranslations.adlibKey($0)] == nil }.map(\.backgroundText)
        if writtenByPeople || !foreign.isEmpty, !adlibs.isEmpty {
            let spoken = await Task.detached(priority: .userInitiated) { LyricsLanguage.perLine(texts + adlibs) }.value
            for adlib in adlibs {
                if let code = spoken[adlib], String(code.prefix(2)) != own { foreign[adlib] = code }
            }
        }
        var supported: [String] = [], missing: [String] = [], unsupported: [String] = []
        for code in Set(foreign.values).sorted() {
            let availability = await LyricsTranslations.availability(of: code)
            if !availability.supported {
                unsupported.append(code)
            } else if availability.installed || !writtenByPeople {  // no download only for adlibs
                supported.append(code)
                if !availability.installed { missing.append(code) }
            }
        }
        guard !Task.isCancelled else { return }
        let counts = Dictionary(grouping: foreign.values, by: { $0 }).mapValues(\.count)
        lineLanguages = foreign
        translatable = supported.sorted { counts[$0, default: 0] > counts[$1, default: 0] }
        untranslatable = unsupported
        missingPacks = missing
        canTranslate = writtenByPeople || !supported.isEmpty
        translationReady = missing.isEmpty
        if showTranslation { startTranslation() }
    }

    private func startTranslation() {
        guard canTranslate, translationReady, translations.isEmpty || writtenByPeople, !translatable.isEmpty, queue.isEmpty else { return }
        if let cached = LyricsTranslations.cached(LyricsTranslations.key(lyricsVersion)) {
            translations = cached
            return
        }
        translationNote = nil
        queue = translatable
        if let first = queue.first { run(first) }
    }

    /// Starts a session for one language; the same language again reruns the session it had.
    private func run(_ code: String) {
        let next = LyricsTranslations.configuration(for: code)
        if configuration?.source == next.source {
            configuration?.invalidate()
        } else {
            configuration = next
        }
    }

    /// Translates the lines of the first language in the queue, then starts the next language's session.
    private func translate(with session: TranslationSession) async {
        guard let code = queue.first else { return }
        let texts = Array(Set(lines.flatMap { [$0.text, $0.backgroundText] }.filter { !$0.isEmpty && lineLanguages[$0] == code }))
        let requests = texts.map { line in
            // Sung short forms ("pa'", "to'") written out, or the phone takes them for other words.
            TranslationSession.Request(sourceText: code.hasPrefix("es") ? SpanishSlang.written(line) : line, clientIdentifier: line)
        }
        do {
            var found: [String: String] = [:]
            for response in try await session.translations(from: requests) {
                if let id = response.clientIdentifier, response.targetText.caseInsensitiveCompare(id) != .orderedSame { found[id] = response.targetText }
            }
            translations.merge(found) { _, new in new }
        } catch where writtenByPeople {  // only the adlibs are missing
            Diagnostics.log("adlib translation failed (\(code)): \(error)")
            queue = []
            return
        } catch {
            translationNote = "Couldn't translate the lines in \(LyricsTranslations.names([code])). If a download was cancelled, turn Show Translation off and on to try again."
            Diagnostics.log("lyrics translation failed (\(code)): \(error)")
        }
        guard !queue.isEmpty else { return }
        queue.removeFirst()
        if let next = queue.first {
            run(next)
        } else if translationNote == nil {
            LyricsTranslations.store(translations, for: LyricsTranslations.key(lyricsVersion))
        }
    }

    /// Three taps change the source, for lyrics that are timed wrong.
    private var syncedSource: some View {
        VStack(alignment: .leading, spacing: 4) {
            source("Synced lyrics", track.info.syncedLyricsSource)
            if switching {
                Text("Looking for other lyrics…").font(.caption).foregroundStyle(.ink.opacity(0.75))
            } else if let switchNote {
                Text(switchNote).font(.caption).foregroundStyle(.ink.opacity(0.75))
            }
        }
        .frame(minWidth: 220, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
        .onTapGesture(count: 3) { otherSource() }
        .accessibilityAction(named: "Try another lyrics source") { otherSource() }
    }

    private func otherSource() {
        guard !switching else { return }
        (switching, switchNote) = (true, nil)
        Task {
            switchNote = await switchSource()
            switching = false
            if switchNote == nil { lastUserScroll = .distantPast }  // back to the line being sung
        }
    }

    @ViewBuilder
    private func source(_ kind: String, _ name: String?) -> some View {
        if let name {
            Text("\(kind) from \(name)")
                .font(.caption)
                .foregroundStyle(.ink.opacity(0.65))
        }
    }
}

/// Highlights the current line and follows playback, unless the user scrolled in the last few seconds.
private struct SyncedLyrics: View {
    let lines: [LyricLine]
    let player: Player
    let proxy: ScrollViewProxy
    @Binding var lastUserScroll: Date
    let readings: [String: [Pronunciation.Word]]?
    let translations: [String: String]
    let rightToLeft: Bool
    let layoutKey: Int
    @State private var index: Int?
    /// Earlier lines that aren't finished yet, when voices overlap.
    @State private var stillSung: Set<Int> = []
    /// The user is reading around: every line is sharp and equally bright.
    @State private var browsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private static let anchor = UnitPoint(x: 0, y: 0.14)

    var body: some View {
        let spacing: CGFloat = readings == nil && translations.isEmpty ? 24 : 30
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(lines) { line in
                if let pauseEnd = line.pauseEnd {
                    pause(from: line.time, to: pauseEnd, isCurrent: line.id == index, spacing: spacing)
                        .id(line.id)
                } else {
                    row(line).id(line.id)
                }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: index)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: stillSung)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: browsing)
        .onAppear {
            let now = currentIndex
            index = now
            stillSung = LRCParser.stillSung(in: lines, before: now, at: player.liveTime)
            if let focus { proxy.scrollTo(focus, anchor: Self.anchor) }
        }
        .task(id: lines) { await follow() }
        .onChange(of: focus) { _, newIndex in
            guard let newIndex, !browsing else { return }
            // In a fast verse the next line is already close: move sooner, so it is in place when it is sung.
            let next = newIndex + 1 < lines.count ? lines[newIndex + 1].time - lines[newIndex].time : 5
            // `next` is in the song's time: at half speed it lasts twice as long.
            withAnimation(reduceMotion ? nil : .smooth(duration: min(0.5, max(0.2, next / player.speed * 0.4)))) {
                proxy.scrollTo(newIndex, anchor: Self.anchor)
            }
        }
        .onChange(of: layoutKey) {  // the lines moved: keep the current one in its place
            guard let focus else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) { proxy.scrollTo(focus, anchor: Self.anchor) }
        }
    }

    /// The line kept at the top: the one before while it isn't finished, so it can't scroll away mid-word.
    private var focus: Int? {
        guard let index else { return nil }
        return stillSung.contains(index - 1) ? index - 1 : index
    }

    private func row(_ line: LyricLine) -> some View {
        let distance = stillSung.contains(line.id) ? 0 : abs(line.id - (index ?? -1))
        let phase: LyricLineView.Phase = distance == 0 ? .current : line.id < (index ?? -1) ? .past : .upcoming
        return LyricLineView(line: line, phase: phase, dimmed: dimmed(distance), words: readings?[line.text],
                             translation: translations[LyricsTranslations.lineKey(line)] ?? translations[line.text],
                             adlibTranslation: line.backgroundText.isEmpty ? nil
                                 : translations[LyricsTranslations.adlibKey(line)] ?? translations[line.backgroundText],
                             rightToLeft: rightToLeft, player: player)
            .blur(radius: blur(distance))
            .contentShape(Rectangle())
            .onTapGesture { player.seek(to: line.time) }
            .accessibilityAddTraits(phase == .current ? [.isButton, .isSelected] : .isButton)
    }

    /// Takes no room, not even the space between lines, unless the song is there.
    private func pause(from start: Double, to end: Double, isCurrent: Bool, spacing: CGFloat) -> some View {
        PauseDots(start: start, end: end, isCurrent: isCurrent, player: player)
            .frame(maxWidth: .infinity, alignment: rightToLeft ? .trailing : .leading)
            .frame(height: isCurrent ? nil : 0)
            .padding(.bottom, isCurrent ? 0 : -spacing)
            .opacity(isCurrent ? 1 : 0)
            .accessibilityHidden(!isCurrent)
    }

    private var currentIndex: Int? { LRCParser.currentIndex(of: lines, at: player.liveTime, lead: 0.15 * player.speed) }

    /// The player's own updates come four times a second, which is late for a line that starts in between.
    private func follow() async {
        while !Task.isCancelled {
            let now = currentIndex
            if now != index { index = now }
            let unfinished = LRCParser.stillSung(in: lines, before: now, at: player.liveTime)
            if unfinished != stillSung { stillSung = unfinished }
            let reading = Date.now.timeIntervalSince(lastUserScroll) < 4
            if reading != browsing { browsing = reading }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    private var plain: Bool { browsing || reduceTransparency || contrast == .increased }

    private func dimmed(_ distance: Int) -> Double {
        if contrast == .increased { return 0.65 }
        return plain ? 0.5 : distance <= 1 ? 0.34 : 0.28
    }

    /// Lines further from the current one are softer, like Apple Music's.
    private func blur(_ distance: Int) -> CGFloat {
        plain || distance == 0 ? 0 : min(CGFloat(distance), 3) * 0.9 + 0.3
    }
}

/// One line that scrolls slowly when it doesn't fit, fading out at the edge instead of ending in "…".
/// With Reduce Motion it stays still, on two lines if it needs them.
private struct MarqueeText: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var width: CGFloat = 0
    @State private var began = Date.now

    private static let gap: CGFloat = 44
    private static let speed: CGFloat = 28  // points per second
    private static let rest = 3.0           // seconds before each round

    var body: some View {
        if reduceMotion {
            Text(text).lineLimit(2)
        } else {
            scrolling
        }
    }

    private var scrolling: some View {
        ViewThatFits(in: .horizontal) {
            Text(text)
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { context in
                let moved = shift(at: context.date)
                HStack(spacing: Self.gap) {
                    Text(text)
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
                    Text(text)
                        .accessibilityHidden(true)
                }
                .fixedSize()
                .offset(x: -moved)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .clipped()
                .mask {
                    LinearGradient(stops: [.init(color: .black.opacity(moved > 0 ? 0 : 1), location: 0),
                                           .init(color: .black, location: 0.06),
                                           .init(color: .black, location: 0.9),
                                           .init(color: .clear, location: 1)],
                                   startPoint: .leading, endPoint: .trailing)
                }
            }
        }
    }

    private func shift(at date: Date) -> CGFloat {
        guard width > 0 else { return 0 }
        let distance = width + Self.gap
        let round = Self.rest + Double(distance / Self.speed)
        let time = max(0, date.timeIntervalSince(began)).truncatingRemainder(dividingBy: round)
        return CGFloat(max(0, time - Self.rest)) * Self.speed
    }
}
