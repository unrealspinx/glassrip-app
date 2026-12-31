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
        .contextMenu {
            if model.player.current != nil {
                Button("Stop Playing", systemImage: "stop.fill", action: model.player.stop)
            }
        }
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
    let onChange: (Double) -> Void
    var onEnd: () -> Void = {}

    @State private var startValue: Double?

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width, 1)
            let dragging = startValue != nil
            ZStack(alignment: .leading) {
                Rectangle().fill(.white.opacity(0.22))
                Rectangle().fill(.white.opacity(dragging ? 1 : fill))
                    .frame(width: width * min(max(value, 0), 1))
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
        if let badge = quality.losslessBadge {
            Button(action: onTap) {
                HStack(spacing: 3) {
                    LosslessMarkView(width: textSize * 1.5, height: textSize * 0.9, lineWidth: 1.1)
                    Text(badge)
                        .font(.system(size: textSize, weight: .semibold))
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.white.opacity(highlighted ? 0.1 : 0), in: .rect(cornerRadius: 5, style: .continuous))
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

/// The Lossless mark: the app's LosslessMark.png when a build adds one (white on clear, tinted like text),
/// else the drawn coil below.
struct LosslessMarkView: View {
    let width: CGFloat
    let height: CGFloat
    let lineWidth: CGFloat

    fileprivate static let image: UIImage? = Bundle.main.path(forResource: "LosslessMark", ofType: "png")
        .flatMap { UIImage(contentsOfFile: $0) }

    var body: some View {
        if let image = Self.image {
            Image(uiImage: image)
                .renderingMode(.template)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: width, height: height)
        } else {
            LosslessMark()
                .stroke(style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                .frame(width: width, height: height)
        }
    }
}

/// The mark as a picture in the text's color, for menus, which only draw pictures.
enum LosslessIcon {
    static let menu: Image = {
        let size = CGSize(width: 25, height: 15)
        let drawn = UIGraphicsImageRenderer(size: size).image { context in
            if let mark = LosslessMarkView.image {
                let scale = min(size.width / mark.size.width, size.height / mark.size.height)
                let fitted = CGSize(width: mark.size.width * scale, height: mark.size.height * scale)
                mark.draw(in: CGRect(x: (size.width - fitted.width) / 2, y: (size.height - fitted.height) / 2,
                                     width: fitted.width, height: fitted.height))
            } else {
                let bounds = CGRect(origin: .zero, size: size).insetBy(dx: 1, dy: 1)
                context.cgContext.addPath(LosslessMark().path(in: bounds).cgPath)
                context.cgContext.setStrokeColor(UIColor.black.cgColor)
                context.cgContext.setLineWidth(1.4)
                context.cgContext.setLineCap(.round)
                context.cgContext.setLineJoin(.round)
                context.cgContext.strokePath()
            }
        }
        return Image(uiImage: drawn.withRenderingMode(.alwaysTemplate))
    }()
}

/// A coil of three loops, drawn to look like Apple's Lossless mark (Apple doesn't offer it as a symbol).
struct LosslessMark: Shape {
    func path(in rect: CGRect) -> Path {
        let points = Self.coil
        let xs = points.map(\.x), ys = points.map(\.y)
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return Path() }
        let scaleX = rect.width / (maxX - minX)
        let scaleY = rect.height / (maxY - minY)
        var path = Path()
        for (index, point) in points.enumerated() {
            let placed = CGPoint(x: rect.minX + (point.x - minX) * scaleX, y: rect.minY + (point.y - minY) * scaleY)
            if index == 0 { path.move(to: placed) } else { path.addLine(to: placed) }
        }
        return path
    }

    /// A prolate cycloid: arches over the top, a small loop at the bottom between them.
    private static let coil: [CGPoint] = {
        let start = CGFloat.pi * 0.5
        let end = CGFloat.pi * 6.5
        let steps = 150
        return (0...steps).map { step in
            let t = start + (end - start) * CGFloat(step) / CGFloat(steps)
            let x: CGFloat = t - 1.7 * sin(t)
            let y: CGFloat = 1.7 * cos(t)
            return CGPoint(x: x, y: y)
        }
    }()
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
            LosslessMarkView(width: 60, height: 36, lineWidth: 2.6)

                .foregroundStyle(.white.opacity(0.62))  // gray, as in Apple Music
                .frame(maxWidth: .infinity)
                .padding(.top, 23)
                .padding(.bottom, 35)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(quality.losslessBadge ?? "Audio Quality")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                if let line = quality.formatLine {
                    Text(line).font(.subheadline).foregroundStyle(.white.opacity(0.6))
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

/// The audio quality settings, opened from the quality card: which networks may use lossless, in a list that
/// folds open, and the lossless format. Half the screen, on Liquid Glass. Settings has the network choice too.
struct AudioQualitySettingsView: View {
    /// The lossless formats the computer says it can send (its /health `losslessCodecs`).
    let codecs: [String]
    @AppStorage(LosslessPolicy.storageKey) private var lossless = LosslessPolicy.Mode.wifi.rawValue
    @AppStorage(LosslessPolicy.codecKey) private var codec = LosslessPolicy.automatic
    @State private var choosing = false
    @Environment(\.dismiss) private var dismiss

    private var mode: LosslessPolicy.Mode { LosslessPolicy.Mode(rawValue: lossless) ?? .wifi }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    DisclosureGroup(isExpanded: $choosing.animation(.smooth)) {
                        ForEach(LosslessPolicy.Mode.allCases) { option in
                            Button {
                                lossless = option.rawValue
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
                        LabeledContent("Use Lossless on", value: mode.title)
                    }
                } footer: {
                    Text("Songs play in Opus or AAC, as chosen in Settings, unless you turn on Lossless in a song's ··· menu. Lossless is about five times larger, so choose which networks may use it.")
                }
                .listRowBackground(Color.white.opacity(0.08))

                Section {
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
                } footer: {
                    Text(codecs.count > 1
                         ? "Applies to the next song you play. Automatic picks the best format your computer can send."
                         : "Your computer sends every lossless song as ALAC, without losing any quality.")
                }
                .listRowBackground(Color.white.opacity(0.08))
            }
            .scrollContentBackground(.hidden)  // the sheet's own Liquid Glass shows through
            .navigationTitle("Audio Quality")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }
}

extension AudioQuality {
    /// "24-bit/176.4 kHz ALAC", as Apple Music writes it.
    var formatLine: String? {
        let codec = Self.name(codec)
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
        VStack(spacing: 0) {
            CapsuleBar(
                value: duration > 0 ? shown / duration : 0,
                label: "Playback position",
                valueText: duration > 0 ? "\(Self.spoken(shown)) of \(Self.spoken(duration))" : "Not available yet",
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
                    Text(Self.format(shown))
                    Spacer()
                    Text(duration > 0 ? "–" + Self.format(max(0, duration - shown)) : "--:--")
                }
                .accessibilityHidden(true)
                if player.isBuffering {
                    Text("Loading…").accessibilityHidden(true)
                } else if let quality = player.shownQuality, quality.losslessBadge != nil {
                    LosslessBadge(quality: quality, onTap: { onQualityTap(quality) }, highlighted: qualityShown)
                }
            }
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(contrast == .increased ? 0.75 : 0.4))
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
