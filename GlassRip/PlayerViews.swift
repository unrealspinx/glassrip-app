import SwiftUI
import UIKit

/// The mini player in the tab bar's accessory, which draws the glass: what the computer is preparing,
/// or what is playing. When the tab bar shrinks on scroll, the accessory moves inline beside it, so the
/// Next button is left out there.
struct MiniPlayer: View {
    let model: AppModel
    let open: () -> Void
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        HStack(spacing: 2) {
            if let request = model.request {
                RequestBar(request: request, client: model.client, cancel: model.cancelRequest)
            } else if let track = model.player.current {
                PlaybackBar(track: track, player: model.player,
                            saving: model.isDownloading(track.key) ? model.savingItem(forKey: track.key) : nil,
                            state: model.playbackState, showsNext: placement != .inline, open: open)
            }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .padding(.leading, 14)
        .padding(.trailing, 6)
    }
}

extension AppModel {
    /// What VoiceOver says after Play and Pause: how the song is doing and where its sound comes from.
    /// Without percentages, so it changes only when that does.
    var playbackState: String {
        guard let track = player.current else { return "" }
        if player.isBuffering { return "Loading" }
        if track.isSaved { return "Saved on iPhone" }
        return isDownloading(track.key) ? "Streaming, downloading" : "Streaming"
    }
}

/// Tells VoiceOver once when a song fails: its message appears away from the control that was used.
struct FailureAnnouncements: ViewModifier {
    let model: AppModel

    func body(content: Content) -> some View {
        content
            .onChange(of: model.player.failure) { _, message in announce(message) }
            .onChange(of: model.request?.failure?.message) { _, message in announce(message) }
    }

    private func announce(_ message: String?) {
        guard let message else { return }
        UIAccessibility.post(notification: .announcement, argument: "Failed. " + message)
    }
}

extension View {
    /// `lines` at ordinary text sizes, and more at the accessibility sizes, where far fewer words fit on a line.
    func rowLineLimit(_ lines: Int) -> some View { modifier(RowLineLimit(lines: lines)) }
}

private struct RowLineLimit: ViewModifier {
    let lines: Int
    @Environment(\.dynamicTypeSize) private var size

    func body(content: Content) -> some View {
        content.lineLimit(size.isAccessibilitySize ? lines + 2 : lines)
    }
}

/// The computer is preparing a track, or couldn't.
private struct RequestBar: View {
    let request: PlayRequest
    let client: ServerClient?
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            RemoteArtwork(path: request.artworkPath, client: client, size: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(request.title)
                    .font(.subheadline.weight(.semibold))
                Text(request.failure?.message ?? request.stage.title)
                    .font(.caption)
                    .foregroundStyle(request.failure == nil ? Color.secondary : Color.red)
                    .accessibilityLabel(request.failure.map { "Failed. " + $0.message } ?? request.stage.title)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if request.failure == nil {
                ProgressView()
                    .frame(width: 32, height: 44)
                    .accessibilityHidden(true)  // the text beside it says what is happening
            }
            Button(request.failure == nil ? "Cancel" : "Dismiss", systemImage: "xmark", action: cancel)
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }
}

private struct PlaybackBar: View {
    let track: Track
    let player: Player
    let saving: SavingItem?
    let state: String
    let showsNext: Bool
    let open: () -> Void

    private var subtitle: String? {
        if let failure = player.failure { return failure }
        if player.isBuffering { return "Loading…" }
        if let saving { return "Downloading \(Int(saving.fraction * 100))%" }
        return track.artist
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                ArtworkView(url: track.artworkURL, size: 32, cornerRadius: 7)
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 5) {
                        Text(track.title)
                            .font(.subheadline.weight(.semibold))
                        if track.info.explicit == true {
                            Image(systemName: "e.square.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Explicit")
                        }
                    }
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(player.failure == nil ? Color.secondary : Color.red)
                            .accessibilityLabel(player.failure == nil ? subtitle : "Failed. " + subtitle)
                    }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .accessibilityHint("Opens the player")

        if player.failure != nil {
            Button("Try Again", systemImage: "arrow.clockwise", action: player.resume)
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        } else {
            Button(player.isPlaying ? "Pause" : "Play",
                   systemImage: player.isPlaying ? "pause.fill" : "play.fill",
                   action: player.togglePlayPause)
                .contentTransition(.symbolEffect(.replace))
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .accessibilityValue(state)
        }

        if showsNext {
            Button("Next track", systemImage: "forward.fill", action: player.next)
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .disabled(!player.hasNext)
                .opacity(player.hasNext ? 1 : 0.35)
        }
    }
}

/// A thick bar without a knob: drag anywhere along it. `value` is 0...1.
struct CapsuleBar: View {
    let value: Double
    let label: String
    let valueText: String
    var step = 0.05
    var fill = 0.5
    /// It is being dragged through something lying over it.
    var held = false
    /// The value right now, read many times a second while `isMoving`, for a bar that moves by itself.
    var live: (() -> Double)?
    var isMoving = false
    let onChange: (Double) -> Void
    var onEnd: () -> Void = {}

    @State private var startValue: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let dragging = startValue != nil || held
            ZStack(alignment: .leading) {
                Rectangle().fill(.ink.opacity(0.22))
                if let live {
                    // Drawn, not laid out: a view's edge jumps from pixel to pixel, which shows as ticking in a slow bar.
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: dragging || !isMoving)) { _ in
                        let part = min(max(dragging ? value : live(), 0), 1)
                        Canvas { context, size in
                            context.fill(Path(CGRect(x: 0, y: 0, width: size.width * part, height: size.height)), with: .color(Color.ink))
                        }
                    }
                    .opacity(dragging ? 1 : fill)
                } else {
                    Rectangle().fill(.ink.opacity(dragging ? 1 : fill))
                        .frame(width: width * min(max(value, 0), 1))
                }
            }
            .frame(height: dragging ? 12 : 7)
            .clipShape(.capsule)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        let start = startValue ?? value
                        startValue = start
                        onChange(min(max(start + drag.translation.width / width, 0), 1))
                    }
                    .onEnded { _ in
                        startValue = nil
                        onEnd()
                    }
            )
            .animation(.easeOut(duration: 0.15), value: dragging)
        }
        .frame(height: 32)
        .accessibilityElement()
        .accessibilityLabel(label)
        .accessibilityValue(valueText)
        .accessibilityAdjustableAction { direction in
            onChange(min(max(value + (direction == .increment ? step : -step), 0), 1))
            onEnd()
        }
    }
}

/// The wavy Lossless mark and "Lossless" or "Hi-Res Lossless", under the seek bar as in Apple Music. Not a button.
/// VoiceOver reads the whole quality, e.g. "Hi-Res Lossless, 24-bit, 96 kilohertz".
struct LosslessBadge: View {
    let quality: AudioQuality
    /// Opens the details card, as tapping the badge does in Apple Music.
    var onTap: () -> Void = {}
    /// Its card is open: a soft box behind it, as in Apple Music.
    var highlighted = false
    @ScaledMetric(relativeTo: .caption2) private var textSize: CGFloat = 11

    var body: some View {
        if let badge = quality.shownBadge {
            Button(action: onTap) {
                HStack(spacing: 3) {
                    if quality.atmos == true {
                        AtmosMarkView(height: min(textSize * 1.2, 24))  // wide: at the largest text it still fits between the times
                    } else {
                        LosslessMarkView(width: textSize * 1.5, height: textSize * 0.9)
                        Text(badge)
                            .font(.system(size: textSize, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.ink.opacity(highlighted ? 0.1 : 0), in: .rect(cornerRadius: 5, style: .continuous))
                .padding(.horizontal, 8)
                .frame(height: 28)  // a comfortable target around a small mark, with no background of its own
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(quality.spokenLabel ?? badge)
            .accessibilityHint("Shows the audio quality")
        }
    }
}

/// The mark as a picture in the text's color, for menus, which only draw pictures.
enum LosslessIcon {
    static let menu = drawn(LosslessMark(), CGSize(width: 25, height: 15))
    /// Dolby's symbol, or the system's for spatial sound in a build without the outline.
    static let atmos = AtmosMarkView.symbol.map { drawn(AtmosShape(outline: $0.path, size: $0.size), CGSize(width: 21, height: 14.9)) }
        ?? Image(systemName: "person.spatialaudio.fill")

    private static func drawn(_ mark: some Shape, _ size: CGSize) -> Image {
        let picture = UIGraphicsImageRenderer(size: size).image { context in
            context.cgContext.addPath(mark.path(in: CGRect(origin: .zero, size: size)).cgPath)
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.fillPath()
        }
        return Image(uiImage: picture.withRenderingMode(.alwaysTemplate))
    }
}

/// Lossless and Dolby Atmos side by side at the end of a song's menu: each plays the song in that copy.
struct CopyButtons: View {
    let play: (LosslessPolicy.Copy) -> Void

    var body: some View {
        ControlGroup {
            Button { play(.lossless) } label: { Label { Text("Lossless") } icon: { LosslessIcon.menu } }
            Button { play(.atmos) } label: { Label { Text("Dolby Atmos") } icon: { LosslessIcon.atmos } }
        }
    }
}

/// Why a song isn't playing in the copy that was asked for.
struct CopyAlert: ViewModifier {
    let model: AppModel
    /// False while another view shows it.
    var isActive = true

    func body(content: Content) -> some View {
        content.alert("Audio Quality", isPresented: Binding(get: { isActive && model.copyNotice != nil },
                                                            set: { if !$0 { model.copyNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text([model.copyNotice?.message, model.copyNotice?.detail].compactMap { $0 }.joined(separator: "\n\n"))
        }
    }
}

/// The Lossless mark, drawn as an outline so it is sharp at any size. The outline comes from the app's
/// LosslessMark.txt when a build adds one (a width, a height, then M x y, L x y, C x1 y1 x2 y2 x y and Z);
/// otherwise it is a coil of three loops.
struct LosslessMark: Shape {
    static let outline = load("LosslessMark")

    static func load(_ name: String) -> (path: Path, size: CGSize)? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        var parts = text.split(whereSeparator: \.isWhitespace).map(String.init)[...]
        func number() -> CGFloat? { parts.popFirst().flatMap(Double.init).map { CGFloat($0) } }
        func point() -> CGPoint? {
            guard let x = number(), let y = number() else { return nil }
            return CGPoint(x: x, y: y)
        }
        guard let width = number(), let height = number(), width > 0, height > 0 else { return nil }
        var path = Path()
        while let command = parts.popFirst() {
            switch command {
            case "M":
                guard let to = point() else { return nil }
                path.move(to: to)
            case "L":
                guard let to = point() else { return nil }
                path.addLine(to: to)
            case "C":
                guard let first = point(), let second = point(), let to = point() else { return nil }
                path.addCurve(to: to, control1: first, control2: second)
            case "Z": path.closeSubpath()
            default: return nil
            }
        }
        return (path, CGSize(width: width, height: height))
    }

    /// A prolate cycloid: arches over the top, a small loop at the bottom between them.
    private static let coil: Path = {
        let start = CGFloat.pi * 0.5, end = CGFloat.pi * 6.5
        var path = Path()
        for step in 0...150 {
            let t = start + (end - start) * CGFloat(step) / 150
            let x: CGFloat = t - 1.7 * sin(t)
            let y: CGFloat = 1.7 * cos(t)
            if step == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        return path
    }()

    func path(in rect: CGRect) -> Path {
        if let (outline, size) = Self.outline {
            let scale = min(rect.width / size.width, rect.height / size.height)
            let move = CGAffineTransform(translationX: rect.midX - size.width * scale / 2, y: rect.midY - size.height * scale / 2)
            return outline.applying(CGAffineTransform(scaleX: scale, y: scale).concatenating(move))
        }
        let line = Self.lineWidth(rect.height), box = rect.insetBy(dx: line / 2, dy: line / 2), bounds = Self.coil.boundingRect
        guard box.width > 0, box.height > 0, bounds.width > 0, bounds.height > 0 else { return Path() }
        let grow = CGAffineTransform(translationX: -bounds.minX, y: -bounds.minY)
            .concatenating(CGAffineTransform(scaleX: box.width / bounds.width, y: box.height / bounds.height))
            .concatenating(CGAffineTransform(translationX: box.minX, y: box.minY))
        return Self.coil.applying(grow).strokedPath(StrokeStyle(lineWidth: line, lineCap: .round, lineJoin: .round))
    }

    private static func lineWidth(_ height: CGFloat) -> CGFloat { max(1, height * 0.1) }
}

/// Badges drawn from outlines in text files a build adds, in LosslessMark.txt's form: sharp at every size.
enum BadgeArt {
    typealias Outline = (path: Path, size: CGSize)
    static let lossless = LosslessMark.load("LosslessBadge")
    static let hiRes = LosslessMark.load("HiResBadge")
    static let master = LosslessMark.load("AdmBadge")
    static let masterMark = LosslessMark.load("AdmMark")
}

struct BadgeArtView: View {
    let art: BadgeArt.Outline
    let height: CGFloat

    var body: some View {
        AtmosShape(outline: art.path, size: art.size)
            .fill(style: FillStyle(eoFill: true))  // the letters have holes
            .frame(width: height * art.size.width / art.size.height, height: height)
    }
}

/// The Dolby Atmos logo from AtmosWide.txt, or AtmosTall.txt with "Atmos" under "Dolby", when a build adds them;
/// else the outline from AtmosMark.txt; else its name in words.
struct AtmosMarkView: View {
    let height: CGFloat
    var tall = false
    private static let wide = LosslessMark.load("AtmosWide")
    private static let stacked = LosslessMark.load("AtmosTall")
    private static let outline = LosslessMark.load("AtmosMark")

    /// Dolby's symbol alone: the two D's the wordmark starts with.
    static let symbol: (path: Path, size: CGSize)? = {
        guard let outline else { return nil }
        var path = Path(), parts = 0
        outline.path.forEach { element in
            if case .move = element { parts += 1 }
            guard parts <= 2 else { return }
            switch element {
            case .move(let to): path.move(to: to)
            case .line(let to): path.addLine(to: to)
            case .quadCurve(let to, let control): path.addQuadCurve(to: to, control: control)
            case .curve(let to, let first, let second): path.addCurve(to: to, control1: first, control2: second)
            case .closeSubpath: path.closeSubpath()
            }
        }
        let box = path.boundingRect
        guard box.width > 0, box.height > 0 else { return nil }
        return (path.offsetBy(dx: -box.minX, dy: -box.minY), box.size)
    }()

    var body: some View {
        if let art = (tall ? Self.stacked : Self.wide) ?? Self.outline {
            BadgeArtView(art: art, height: height)
        } else {
            Text("Dolby Atmos").font(.system(size: height * 0.75, weight: .semibold)).lineLimit(1).fixedSize()
        }
    }
}

private struct AtmosShape: Shape {
    let outline: Path
    let size: CGSize

    func path(in rect: CGRect) -> Path {
        let scale = min(rect.width / size.width, rect.height / size.height)
        let move = CGAffineTransform(translationX: rect.midX - size.width * scale / 2, y: rect.midY - size.height * scale / 2)
        return outline.applying(CGAffineTransform(scaleX: scale, y: scale).concatenating(move))
    }
}

struct LosslessMarkView: View {
    let width: CGFloat
    let height: CGFloat

    var body: some View { LosslessMark().fill().frame(width: width, height: height) }
}

/// Apple Music's card for the quality badge: the mark, the quality, its bit depth, sample rate and codec,
/// a way to the setting, and OK. The dimming behind it is drawn by the player, so it can fade on its own.
struct AudioQualityCard: View {
    let quality: AudioQuality
    let openSettings: () -> Void
    let close: () -> Void

    // Measured from Apple Music: 300 pt wide, the buttons 44 pt high and 14 pt from the edges,
    // corners concentric with them, the text 14 pt further in.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if quality.atmos == true { AtmosMarkView(height: 46, tall: true) } else { LosslessMarkView(width: 60, height: 36) }
            }
                .foregroundStyle(.white.opacity(0.62))  // gray, as in Apple Music
                .frame(maxWidth: .infinity)
                .padding(.top, 23)
                .padding(.bottom, 35)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(quality.shownBadge ?? "Audio Quality")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                if let line = quality.formatLine {
                    Text(line).font(.subheadline).foregroundStyle(.white.opacity(0.6))
                }
                if let explanation = quality.explanation {
                    Text(explanation)
                        .font(.footnote)
                        .foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 6)
                }
            }
            .padding(.horizontal, 14)
            Button(action: openSettings) {
                Text("Audio Quality Settings")
                    .font(.body)
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(.white.opacity(0.14), in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .padding(.top, 18)
            Button(action: close) {
                Text("OK")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.black)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(.white, in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .padding(.top, 8)
        }
        .padding(14)
        .frame(maxWidth: 300)
        .glassEffect(.regular, in: .rect(cornerRadius: 36, style: .continuous))  // Liquid Glass, as in Apple Music
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, close)
    }
}

/// The audio quality settings, opened from the quality card: which networks may use lossless and Dolby
/// Atmos, in lists that fold open, and the lossless format. Half the screen, on Liquid Glass. Settings has the
/// network choices too.
struct AudioQualitySettingsView: View {
    /// The lossless formats the computer says it can send (its /health `losslessCodecs`).
    let codecs: [String]
    /// The song playing.
    var quality: AudioQuality?
    @AppStorage(LosslessPolicy.storageKey) private var lossless = LosslessPolicy.Mode.wifi.rawValue
    @AppStorage(LosslessPolicy.codecKey) private var codec = LosslessPolicy.automatic
    @AppStorage(LosslessPolicy.atmosStorageKey) private var atmos = LosslessPolicy.Mode.wifi.rawValue
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NetworkChoice(title: "Use Lossless on", choice: $lossless)
                    NetworkChoice(title: "Use Dolby Atmos on", choice: $atmos)
                    if codecs.count > 1 {
                        Picker("Format", selection: $codec) {
                            Text("Automatic").tag(LosslessPolicy.automatic)
                            ForEach(codecs, id: \.self) { name in
                                Text(AudioQuality.name(name) ?? name).tag(name)
                            }
                        }
                    } else {
                        LabeledContent("Format", value: AudioQuality.name(codecs.first) ?? "ALAC")
                    }
                    if let origin = quality?.origin {  // of the song playing
                        LabeledContent("Source", value: origin)
                        if let seconds = quality?.originSeconds {
                            LabeledContent("Time to Reach", value: "\(seconds.formatted(.number.precision(.fractionLength(seconds < 10 ? 1 : 0)))) s")
                                .accessibilityValue("\(seconds.formatted(.number.precision(.fractionLength(0...1)))) seconds")
                        }
                    }
                } footer: {
                    Text("Turn on Lossless for a song in its ··· menu. It's about five times larger. Dolby Atmos plays on the networks chosen here when your computer has it, without the equalizer.")
                }
                .listRowBackground(Color.white.opacity(0.08))
            }
            .scrollContentBackground(.hidden)  // the sheet's own Liquid Glass shows through
            .contentMargins(.top, 8, for: .scrollContent)  // right under the title
            .navigationTitle("Audio Quality")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.hidden)  // one height: there is nothing to drag it to
    }
}

/// The networks something may use, as a row that folds open.
private struct NetworkChoice: View {
    let title: String
    @Binding var choice: String
    @State private var choosing = false

    private var mode: LosslessPolicy.Mode { LosslessPolicy.Mode(rawValue: choice) ?? .wifi }

    var body: some View {
        DisclosureGroup(isExpanded: $choosing.animation(.smooth)) {
            ForEach(LosslessPolicy.Mode.allCases) { option in
                Button {
                    choice = option.rawValue
                    withAnimation(.smooth) { choosing = false }
                } label: {
                    HStack {
                        Text(option.title).foregroundStyle(.white)
                        Spacer()
                        if option == mode {
                            Image(systemName: "checkmark")
                                .fontWeight(.semibold)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(option == mode ? .isSelected : [])
            }
        } label: {
            LabeledContent(title, value: mode.title)
        }
    }
}

extension AudioQuality {
    /// "Dolby Atmos", "Lossless" or "Hi-Res Lossless"; nil when the player shows no badge.
    var shownBadge: String? { atmos == true ? "Dolby Atmos" : losslessBadge }

    /// "24-bit/176.4 kHz ALAC", as Apple Music writes it.
    var formatLine: String? {
        let codec = Self.name(codec)
        if atmos == true { return detail ?? codec }  // "E-AC-3 · 48 kHz"; the title says Dolby Atmos
        let parts = [detail, codec == detail ? nil : codec].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

extension Player {
    /// The quality to show for the current song: what the computer measured, or else what the iPhone read from
    /// the audio (songs saved before the computer measured them).
    var shownQuality: AudioQuality? {
        if let measured = current?.info.audioQuality, let kind = measured.classification, kind != .unknown {
            return measured
        }
        return quality
    }

    /// "Opus · 77 kbps": the current song's format and average bitrate.
    var formatText: String? {
        let quality = shownQuality
        let rate = quality?.bitrate ?? measured?.bitrate
        let parts = [quality?.label ?? AudioQuality.name(measured?.codec), rate.map(AudioQuality.kbps)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Elapsed and remaining time with a seek bar. Reads the playback time, so keep it a small leaf view.
struct PlaybackScrubber: View {
    let player: Player
    /// The quality card is open.
    var qualityShown = false
    /// Tapping the Lossless badge.
    var onQualityTap: (AudioQuality) -> Void = { _ in }
    @State private var dragValue: Double?
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let duration = player.duration
        let shown = dragValue ?? player.currentTime
        // The times are real ones: a 4:00 song at 0.8× lasts 5:00. The song's own clock, which the lyrics follow, stays.
        let speed = player.speed
        VStack(spacing: 0) {
            CapsuleBar(
                value: duration > 0 ? shown / duration : 0,
                label: "Playback position",
                valueText: duration > 0 ? "\(Self.spoken(shown / speed)) of \(Self.spoken(duration / speed))" : "Not available yet",
                live: { duration > 0 ? player.glidingTime / duration : 0 },
                isMoving: player.isPlaying && !player.isBuffering,
                onChange: { fraction in
                    player.isScrubbing = true
                    dragValue = fraction * duration
                },
                onEnd: {
                    if let dragValue { player.seek(to: dragValue) }
                    dragValue = nil
                    player.isScrubbing = false
                }
            )
            .disabled(duration <= 0)
            .accessibilityAddTraits(.updatesFrequently)  // VoiceOver reads it at its own pace, not on every tick

            // The times at the ends; between them, as in Apple Music, the Lossless badge (or Loading…).
            ZStack {
                HStack {
                    Text(Self.format(shown / speed))
                    Spacer()
                    Text(duration > 0 ? "–" + Self.format(max(0, duration - shown) / speed) : "--:--")
                }
                .accessibilityHidden(true)
                if player.isBuffering {
                    Text("Loading…").accessibilityHidden(true)
                } else if let quality = player.shownQuality, quality.shownBadge != nil {
                    LosslessBadge(quality: quality, onTap: { onQualityTap(quality) }, highlighted: qualityShown)
                }
            }
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.ink.opacity(contrast == .increased ? 0.75 : 0.4))
            .frame(minHeight: 28)
            .padding(.top, -2)
            .offset(y: -9)  // closer to the bar, as in Apple Music; the layout below keeps its place
        }
    }

    /// "1 minute, 5 seconds", which VoiceOver can't misread as it can "1:05".
    static func spoken(_ seconds: Double) -> String {
        let whole = seconds.isFinite ? max(0, Int(seconds)) : 0
        return Duration.seconds(whole).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .wide))
    }

    static func format(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}
