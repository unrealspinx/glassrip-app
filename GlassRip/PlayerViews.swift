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

    var body: some View {
        if let badge = quality.losslessBadge {
            Button(action: onTap) {
                HStack(spacing: 4) {
                    LosslessMarkView(width: 16, height: 9, lineWidth: 1.2)
                    Text(badge)
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .fixedSize()
                }
                .padding(.horizontal, 8)
                .frame(minHeight: 28)
                .contentShape(.capsule)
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

    private static let image: UIImage? = Bundle.main.path(forResource: "LosslessMark", ofType: "png")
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
/// a way to the setting, and OK.
struct AudioQualityCard: View {
    let quality: AudioQuality
    let openSettings: () -> Void
    let close: () -> Void

    /// "24-bit/176.4 kHz ALAC"
    private var detailLine: String? {
        let codec = AudioQuality.name(quality.codec)
        let parts = [quality.detail, codec == quality.detail ? nil : codec].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.35)
                .ignoresSafeArea()
                .onTapGesture(perform: close)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                LosslessMarkView(width: 60, height: 36, lineWidth: 2.6)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 18)
                    .accessibilityHidden(true)
                Text(quality.losslessBadge ?? "Audio Quality")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                if let detailLine {
                    Text(detailLine).font(.subheadline).foregroundStyle(.white.opacity(0.65))
                }
                if let technical = quality.technicalLine {
                    Text(technical).font(.footnote).foregroundStyle(.white.opacity(0.5))
                }
                Button(action: openSettings) {
                    Text("Audio Quality Settings").frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.glass)
                .controlSize(.large)
                .padding(.top, 18)
                Button(action: close) {
                    Text("OK").font(.headline).foregroundStyle(.black).frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.glassProminent)
                .tint(.white)
                .controlSize(.large)
            }
            .foregroundStyle(.white)
            .padding(22)
            .frame(maxWidth: 300)
            .glassEffect(.regular, in: .rect(cornerRadius: 34))
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape, close)
        }
        .transition(.opacity.combined(with: .scale(scale: 0.92)))
    }
}

/// The Lossless setting on its own, opened from the quality card. Settings has the same picker.
struct AudioQualitySettingsView: View {
    @AppStorage(LosslessPolicy.storageKey) private var lossless = LosslessPolicy.Mode.wifi.rawValue
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Lossless", selection: $lossless) {
                        ForEach(LosslessPolicy.Mode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                } footer: {
                    Text("Lossless and Hi-Res Lossless songs are about five times larger than others, so choose which networks may use them. Hi-Res Lossless is more than 16-bit or more than 48 kHz.")
                }
            }
            .navigationTitle("Audio Quality")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium])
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
}

/// Elapsed and remaining time with a seek bar. Reads the playback time, so keep it a small leaf view.
struct PlaybackScrubber: View {
    let player: Player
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
                    LosslessBadge(quality: quality) { onQualityTap(quality) }
                }
            }
            .font(.caption.weight(.medium).monospacedDigit())
            .foregroundStyle(.white.opacity(contrast == .increased ? 0.75 : 0.4))
            .padding(.top, -2)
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
