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

    var body: some View {
        if let badge = quality.losslessBadge {
            HStack(spacing: 4) {
                LosslessMark()
                    .stroke(style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
                    .frame(width: 15, height: 9)
                Text(badge)
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
                    .fixedSize()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(quality.spokenLabel ?? badge)
        }
    }
}

/// Two waves crossing, drawn to resemble Apple's Lossless mark (Apple doesn't offer it as a symbol).
struct LosslessMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let steps = 24
        for phase in [CGFloat(0), CGFloat.pi] {
            for step in 0...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let angle: CGFloat = t * 2 * .pi + phase
                let x: CGFloat = rect.minX + rect.width * t
                let y: CGFloat = rect.midY + rect.height * 0.42 * sin(angle)
                let point = CGPoint(x: x, y: y)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return path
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
                    LosslessBadge(quality: quality)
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
