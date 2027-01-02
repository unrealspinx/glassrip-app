import SwiftUI

/// The badges of an album and their explanations, as Apple Music shows them. An album has a badge once one of its
/// songs on this iPhone has had that quality; a Hi-Res Lossless one also makes it a Digital Master.
enum BadgeInfo: Identifiable, Hashable {
    case atmos
    case lossless(AudioQuality)
    case master

    var id: Self { self }

    var title: String {
        switch self {
        case .atmos: "Dolby Atmos"
        case .lossless(let quality): quality.losslessBadge ?? "Lossless"
        case .master: "Apple Digital Master"
        }
    }

    var text: String {
        switch self {
        case .atmos: AudioQuality.atmosExplanation
        case .lossless(let quality): quality.explanation ?? ""
        case .master: "Apple Digital Masters start from 24-bit files and are optimized to bring the best-sounding audio to Apple products."
        }
    }

    var link: URL? {
        switch self {
        case .atmos: URL(string: "https://support.apple.com/en-us/109354")
        case .lossless: URL(string: "https://support.apple.com/en-us/118295")
        case .master: URL(string: "https://www.apple.com/apple-music/apple-digital-masters/")
        }
    }

    /// The badges for an album whose saved songs have these qualities, in Apple Music's order. The lossless one is
    /// described by the best of the lossless songs.
    static func album(_ qualities: [AudioQuality]) -> [BadgeInfo] {
        var badges: [BadgeInfo] = []
        if qualities.contains(where: { $0.atmos == true }) { badges.append(.atmos) }
        func rank(_ quality: AudioQuality) -> (Int, Int, Int) {
            (quality.classification == .hires ? 1 : 0, quality.sampleRate ?? 0, quality.bitDepth ?? 0)
        }
        let best = qualities.filter { $0.losslessBadge != nil }.max { rank($0) < rank($1) }
        if let best { badges.append(.lossless(best)) }
        if best?.classification == .hires { badges.append(.master) }
        return badges
    }
}

/// The Dolby Atmos and lossless qualities each song has had on this iPhone, by its key, so its album keeps those
/// badges after the song is switched to another copy.
enum SeenQualities {
    private static let storageKey = "seenQualities"

    private static var all: [String: Data] {
        UserDefaults.standard.dictionary(forKey: storageKey) as? [String: Data] ?? [:]
    }

    static func of(_ key: String?) -> [AudioQuality] {
        guard let key, let data = all[key] else { return [] }
        return (try? JSONDecoder().decode([AudioQuality].self, from: data)) ?? []
    }

    static func remember(_ quality: AudioQuality?, for key: String?) {
        guard let key, let quality, quality.atmos == true || quality.losslessBadge != nil else { return }
        var list = of(key).filter { ($0.atmos == true) != (quality.atmos == true) }
        list.append(quality)
        var songs = all
        songs[key] = try? JSONEncoder().encode(list)
        UserDefaults.standard.set(songs, forKey: storageKey)
    }

    static func forget(_ key: String?) {
        guard let key else { return }
        var songs = all
        songs[key] = nil
        UserDefaults.standard.set(songs, forKey: storageKey)
    }
}

extension AudioQuality {
    static let atmosExplanation = "Dolby Atmos is an immersive audio experience that surrounds you with sound from all sides, including above."

    /// Apple Music's sentence about this quality, with this song's codec, bit depth and sample rate.
    var explanation: String? {
        if atmos == true { return Self.atmosExplanation }
        guard let badge = losslessBadge else { return nil }
        let name = switch codec {
        case "alac"?: "Apple Lossless Audio Codec (ALAC)"
        case "flac"?: "Free Lossless Audio Codec (FLAC)"
        default: Self.name(codec) ?? "lossless audio"
        }
        let values = [bitDepth.map { "\($0)-bit" }, sampleRate.map { "\(Self.kilohertz($0)) kHz" }].compactMap { $0 }
        let limit = values.isEmpty ? "" : " up to " + values.joined(separator: "/")
        return "\(badge) uses \(name) for bit-for-bit accuracy\(limit)."
    }
}

/// The row under an album's description: Dolby Atmos, Lossless or Hi-Res Lossless, Apple Digital Master. Each opens
/// its explanation.
struct AlbumBadgeRow: View {
    let badges: [BadgeInfo]
    let open: (BadgeInfo) -> Void
    @ScaledMetric(relativeTo: .footnote) private var height: CGFloat = 20

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) { buttons }
            VStack(alignment: .leading, spacing: 4) { buttons }  // at the largest text sizes
        }
        .foregroundStyle(.ink.opacity(0.6))
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var buttons: some View {
        ForEach(badges) { badge in
            Button { open(badge) } label: {
                mark(badge)
                    .frame(minHeight: 44)  // a comfortable target around a small badge
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(badge.title)
            .accessibilityHint("Explains the badge")
        }
    }

    @ViewBuilder
    private func mark(_ badge: BadgeInfo) -> some View {
        switch badge {
        case .atmos:
            AtmosMarkView(height: height, tall: true)
        case .lossless(let quality):
            if let art = quality.classification == .hires ? BadgeArt.hiRes : BadgeArt.lossless {
                BadgeArtView(art: art, height: height)
            } else {  // a build without the outlines
                HStack(spacing: 4) {
                    LosslessMarkView(width: height * 1.35, height: height * 0.8)
                    Text(quality.classification == .hires ? "Hi-Res\nLossless" : "Lossless").font(.caption2.weight(.medium))
                }
            }
        case .master:
            if let art = BadgeArt.master {
                BadgeArtView(art: art, height: height)
            } else {
                Text("Apple\nDigital Master").font(.caption2.weight(.medium))
            }
        }
    }
}

/// A badge's explanation on a Liquid Glass card over the dimmed screen, like the player's audio quality card.
private struct BadgeCard: View {
    let info: BadgeInfo
    let close: () -> Void
    @State private var shown = false
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.black.opacity(shown ? 0.42 : 0)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture { dismiss() }
                .accessibilityHidden(true)
            card
                .opacity(shown ? 1 : 0)
                .scaleEffect(shown || reduceMotion ? 1 : 0.94)
        }
        .onAppear { withAnimation(.smooth(duration: 0.22)) { shown = true } }
    }

    private var card: some View {
        VStack(spacing: 0) {
            symbol
                .foregroundStyle(.white.opacity(0.62))
                .padding(.top, 23)
                .padding(.bottom, 24)
                .accessibilityHidden(true)
            Text(info.title)
                .font(.headline)
                .foregroundStyle(.white)
                .accessibilityAddTraits(.isHeader)
            Text(info.text)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.top, 6)
            if let link = info.link {
                Button { openURL(link) } label: {
                    Text("Learn More")
                        .font(.body)
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(.white.opacity(0.14), in: .capsule)
                        .contentShape(.capsule)
                }
                .buttonStyle(.plain)
                .padding(.top, 18)
            }
            Button(action: dismiss) {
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
        .glassEffect(.regular, in: .rect(cornerRadius: 36, style: .continuous))
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 24)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape, dismiss)
    }

    @ViewBuilder
    private var symbol: some View {
        switch info {
        case .atmos:
            if let art = AtmosMarkView.symbol { BadgeArtView(art: art, height: 56) }
        case .lossless:
            LosslessMarkView(width: 90, height: 54)
        case .master:
            if let art = BadgeArt.masterMark { BadgeArtView(art: art, height: 66) }
        }
    }

    private func dismiss() {
        withAnimation(.smooth(duration: 0.18)) { shown = false } completion: { close() }
    }
}

extension View {
    /// Shows a badge's card over the whole screen, tab bar and mini player included.
    func badgeCard(_ info: Binding<BadgeInfo?>) -> some View {
        fullScreenCover(item: info) { shown in
            BadgeCard(info: shown) {
                withTransaction(\.disablesAnimations, true) { info.wrappedValue = nil }
            }
            .presentationBackground(.clear)
        }
    }
}
