import SwiftUI
import Translation

/// One lyric line: the words, optionally with their pronunciation under each word and a translation below.
/// With word times, the words of the current line fill in as they are sung.
struct LyricLineView: View {
    enum Phase { case past, current, upcoming }

    let line: LyricLine
    let phase: Phase
    /// Opacity of a line that isn't the current one.
    let dimmed: Double
    let words: [Pronunciation.Word]?   // set only while pronunciation is shown
    let translation: String?
    let adlibTranslation: String?
    let rightToLeft: Bool
    let player: Player

    private static let unsung = 0.5  // how bright the words still to come are
    private static let font = Font.largeTitle.bold()
    private static let adlibFont = Font.title2.bold()
    /// The room between two words, about a quarter of the letters' size.
    @ScaledMetric(relativeTo: .largeTitle) private var wordGap: CGFloat = 8.5
    @ScaledMetric(relativeTo: .title2) private var adlibGap: CGFloat = 5.5

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Group {
                if line.words.isEmpty {
                    lyricAndAdlibs(at: nil)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: phase != .current || !player.isPlaying)) { _ in
                        lyricAndAdlibs(at: time)
                    }
                }
            }
            .environment(\.layoutDirection, rightToLeft ? .rightToLeft : .leftToRight)
            .frame(maxWidth: .infinity, alignment: rightToLeft != line.otherVoice ? .trailing : .leading)
            .opacity(lyricOpacity)
            if let translation {
                translated(translation, following: line.words).font(.title2.weight(.semibold))
            }
            if let adlibTranslation {  // smaller, as the adlib is under its line
                translated(adlibTranslation, following: line.background).font(.headline).opacity(0.85)
            }
        }
        .foregroundStyle(.ink)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenText)
    }

    /// Fills in at the pace of the words it translates, a little softer. Without word times it is just text.
    private func translated(_ text: String, following words: [LyricWord]) -> some View {
        let timed = LRCParser.translated(text, following: words)
        return Group {
            if timed.isEmpty {
                Text(text).opacity(phase == .current ? 0.55 : dimmed)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: phase != .current || !player.isPlaying)) { _ in
                    flow(timed, gap: adlibGap, at: time, rightToLeft: LyricsTranslations.isRightToLeft)
                }
                .opacity(phase == .current ? 0.85 : lyricOpacity)
            }
        }
        .multilineTextAlignment(line.otherVoice ? .trailing : .leading)
        .frame(maxWidth: .infinity, alignment: line.otherVoice ? .trailing : .leading)
    }

    private var spokenText: String {
        let parts: [String?] = [line.text.isEmpty ? "Music" : line.text,
                                line.backgroundText.isEmpty ? nil : line.backgroundText, translation, adlibTranslation]
        return parts.compactMap { $0 }.joined(separator: ". ")
    }

    /// Words still to come are already drawn at `unsung`, so nothing jumps when their line's turn comes.
    private var lyricOpacity: Double {
        switch phase {
        case .current: 1
        case .past: dimmed
        case .upcoming: line.words.isEmpty ? dimmed : min(1, dimmed / Self.unsung)
        }
    }

    private var time: Double {
        switch phase {
        case .past: Double.infinity
        case .upcoming: -Double.infinity
        case .current: player.isPlaying ? player.liveTime : player.currentTime
        }
    }

    /// Another voice's line ends where the main voice's lines start: on the right, or on the left for Arabic.
    private var side: HorizontalAlignment { line.otherVoice ? .trailing : .leading }

    private func lyricAndAdlibs(at time: Double?) -> some View {
        VStack(alignment: side, spacing: 4) {
            lyric(at: time)
            if !line.background.isEmpty {
                flow(line.background, gap: adlibGap, at: time).font(Self.adlibFont).opacity(0.75)
            } else if !line.backgroundText.isEmpty {
                Text(line.backgroundText).font(Self.adlibFont).opacity(0.75)
            }
        }
        .multilineTextAlignment(line.otherVoice ? .trailing : .leading)
    }

    @ViewBuilder
    private func lyric(at time: Double?) -> some View {
        if line.text.isEmpty {
            Text("♪").font(Self.font)
        } else if let words, words.contains(where: { $0.reading != nil }) {
            let times = LRCParser.times(of: words.map(\.text), in: line.words)
            WordFlow(trailing: line.otherVoice) {
                ForEach(Array(words.enumerated()), id: \.offset) { index, word in
                    let sung = fill(at: time, times?[index].start, times?[index].end)
                    VStack(alignment: .leading, spacing: 2) {
                        text(word.text, fill: sung).font(Self.font)
                        text(word.reading ?? " ", fill: sung)
                            .font(.headline)
                            .environment(\.layoutDirection, .leftToRight)
                    }
                }
            }
        } else if line.words.isEmpty {
            Text(line.text).font(Self.font)
        } else {
            flow(line.words, gap: wordGap, at: time).font(Self.font)
        }
    }

    /// The layout puts the room between words itself. A space at the end of a text isn't always drawn: on lines
    /// that end at the right it stuck words together.
    private func flow(_ words: [LyricWord], gap: CGFloat, at time: Double?, rightToLeft: Bool? = nil) -> some View {
        WordFlow(spacing: 0, lineSpacing: 0, trailing: line.otherVoice) {
            ForEach(Array(LRCParser.wrapGroups(words).enumerated()), id: \.offset) { _, group in
                let endsWord = group.last?.text.hasSuffix(" ") == true
                HStack(spacing: 0) {
                    ForEach(Array(group.enumerated()), id: \.offset) { _, word in
                        text(word.text.trimmingCharacters(in: .whitespaces), fill: fill(at: time, word.start, word.end),
                             rightToLeft: rightToLeft)
                    }
                }
                .lineLimit(group.count > 1 ? 1 : nil)  // syllables wider than the row get smaller instead of breaking
                .minimumScaleFactor(group.count > 1 ? 0.4 : 1)
                .layoutValue(key: GapAfter.self, value: endsWord ? gap : 0)
            }
        }
    }

    /// How much of a word has been sung, 0 to 1. Words without a time count as sung.
    private func fill(at time: Double?, _ start: Double?, _ end: Double?) -> Double {
        guard let time, let start, let end else { return 1 }
        if time >= end { return 1 }
        return time <= start ? 0 : (time - start) / (end - start)
    }

    private func text(_ text: String, fill: Double, rightToLeft: Bool? = nil) -> some View {
        Text(text).foregroundStyle(Self.gradient(fill: fill, softness: min(0.5, 1.2 / Double(max(text.count, 1))),
                                                 rightToLeft: rightToLeft ?? self.rightToLeft))
    }

    /// White up to the point being sung, fading over about one letter to the brightness of the words to come.
    private static func gradient(fill: Double, softness: Double, rightToLeft: Bool) -> LinearGradient {
        let edge = fill * (1 + softness) - softness
        func ink(at x: Double) -> Color {
            let faded = min(max((x - edge) / softness, 0), 1)
            return .ink.opacity(1 - faded * (1 - unsung))
        }
        let places = [0, edge, edge + softness, 1].filter { (0...1).contains($0) }.sorted()
        return LinearGradient(stops: places.map { Gradient.Stop(color: ink(at: $0), location: $0) },
                              startPoint: rightToLeft ? .trailing : .leading, endPoint: rightToLeft ? .leading : .trailing)
    }
}

/// The three dots shown while nobody sings. They fill one after another until the next line starts.
struct PauseDots: View {
    let start: Double
    let end: Double
    let isCurrent: Bool
    let player: Player
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 13

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !isCurrent || !player.isPlaying)) { _ in
            let time = player.isPlaying ? player.liveTime : player.currentTime
            let progress: Double = min(max((time - start) / max(end - start, 0.1), 0), 1)
            let pulse: CGFloat = reduceMotion ? 1 : 1 + 0.08 * CGFloat(sin((time - start) * Double.pi / 2))
            HStack(spacing: size * 0.65) {
                ForEach(0..<3, id: \.self) { dot in
                    let filled: Double = min(max(progress * 3 - Double(dot), 0), 1)
                    Circle()
                        .fill(.ink.opacity(0.3 + 0.7 * filled))
                        .frame(width: size, height: size)
                }
            }
            .scaleEffect(pulse, anchor: .leading)
        }
        .padding(.vertical, size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Instrumental")
    }
}

/// The room `WordFlow` leaves after a word, unless it ends its row.
private struct GapAfter: LayoutValueKey {
    static let defaultValue: CGFloat = 0
}

/// Lays words out left to right (right to left for Arabic) and wraps them, keeping each reading under its word.
struct WordFlow: Layout {
    var spacing: CGFloat = 10
    var lineSpacing: CGFloat = 8
    /// Rows end at the trailing edge, for a line sung by another voice.
    var trailing = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0, x + size.width > width { y += rowHeight + lineSpacing; x = 0; rowHeight = 0 }
            widest = max(widest, x + size.width)
            x += size.width + spacing + subview[GapAfter.self]
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: min(widest, width), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // The rows first, so each can start where its width puts it.
        var rows: [[(index: Int, size: CGSize, gap: CGFloat)]] = [[]]
        var used: CGFloat = 0
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            if used > 0, used + size.width > bounds.width {
                rows.append([])
                used = 0
            }
            let gap = spacing + subviews[index][GapAfter.self]
            rows[rows.count - 1].append((index, size, gap))
            used += size.width + gap
        }
        var y = bounds.minY
        for row in rows where !row.isEmpty {
            let width: CGFloat = row.reduce(0) { $0 + $1.size.width + $1.gap } - (row.last?.gap ?? 0)
            var x = trailing ? bounds.maxX - width : bounds.minX
            for item in row {
                // A little extra width, so rounding can't push a word's last letter onto a second line.
                subviews[item.index].place(at: CGPoint(x: x, y: y),
                                           proposal: ProposedViewSize(width: item.size.width + 0.5, height: item.size.height))
                x += item.size.width + item.gap
            }
            y += (row.map(\.size.height).max() ?? 0) + lineSpacing
        }
    }
}

/// The small round button at the bottom left of the lyrics, like Apple Music's: a menu when there are two
/// choices, a plain switch when there is one.
struct LyricsOptionsButton: View {
    let canTranslate: Bool
    let canPronounce: Bool
    @Binding var showTranslation: Bool
    @Binding var showPronunciation: Bool

    private var active: Bool { (canTranslate && showTranslation) || (canPronounce && showPronunciation) }

    var body: some View {
        Group {
            if canTranslate && canPronounce {
                Menu {
                    Toggle("Show Translation", systemImage: "translate", isOn: $showTranslation)
                    Toggle("Show Pronunciation", systemImage: "character.phonetic", isOn: $showPronunciation)
                } label: { label }
            } else {
                Button {
                    if canTranslate { showTranslation.toggle() } else { showPronunciation.toggle() }
                } label: { label }
                .buttonStyle(.plain)
            }
        }
        .accessibilityLabel(canTranslate && canPronounce ? "Translation and pronunciation"
                            : canTranslate ? "Show translation" : "Show pronunciation")
        .accessibilityValue(active ? "On" : "Off")
    }

    /// A small glyph in a circle: soft glass while off, filled white with the glyph cut out while on.
    private var label: some View {
        ZStack {
            Circle().fill(.ink.opacity(active ? 0.75 : 0.18))
            Image(systemName: "translate")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.ink)
                .blendMode(active ? .destinationOut : .normal)
        }
        .compositingGroup()
        .background {
            if !active { Circle().fill(.ultraThinMaterial) }
        }
        .frame(width: 34, height: 34)
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .animation(.easeInOut(duration: 0.2), value: active)
    }
}

/// Translations made on the phone with Apple's Translation framework, kept while the app runs.
@MainActor
enum LyricsTranslations {
    private static var cache: [String: [String: String]] = [:]

    static var target: Locale.Language { Locale.current.language }
    static var isRightToLeft: Bool { target.characterDirection == .rightToLeft }

    static func key(_ lyricsVersion: String) -> String {
        "\(lyricsVersion)|\(target.minimalIdentifier)"
    }
    static func cached(_ key: String) -> [String: String]? { cache[key] }
    static func store(_ translations: [String: String], for key: String) { cache[key] = translations }

    /// A line's own key: two lines with the same words can have different parts of a sentence's meaning.
    static func lineKey(_ line: LyricLine) -> String { "\(Int((line.time * 1000).rounded()))\u{1}\(line.text)" }

    static func adlibKey(_ line: LyricLine) -> String { lineKey(line) + "\u{1}adlib" }

    /// The translation that came with the lyrics, when there is one in the phone's language: each line's text and
    /// its meaning, matched by the lines' times. A line shown in two parts has its meaning under the last one.
    static func written(_ all: [String: String]?, for lines: [LyricLine]) -> [String: String] {
        let own = target
        let code = (all ?? [:]).keys.sorted().first { key in
            let language = Locale.Language(identifier: key)
            return language.languageCode == own.languageCode && language.script == own.script
        }
        guard let code, let text = all?[code] else { return [:] }
        var meanings: [Int: String] = [:]
        for line in LRCParser.parse(text) { meanings[Int((line.time * 1000).rounded())] = line.text }
        var found: [String: String] = [:]
        for line in lines where !line.text.isEmpty {
            guard var meaning = meanings[Int((line.time * 1000).rounded())] else { continue }
            if !line.backgroundText.isEmpty {  // its brackets are shown apart, as the adlib's own meaning
                let adlib = meaning.matches(of: #/\(([^)]*)\)/#).map { LRCParser.capitalized($0.output.1.trimmingCharacters(in: .whitespaces)) }
                    .joined(separator: " ")
                let main = meaning.replacingOccurrences(of: #"\s*\([^)]*\)"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
                if main.contains(where: \.isLetter) {
                    meaning = main
                    if adlib.contains(where: \.isLetter), adlib.caseInsensitiveCompare(line.backgroundText) != .orderedSame {
                        found[adlibKey(line)] = adlib
                    }
                }
            }
            if !meaning.isEmpty, meaning.caseInsensitiveCompare(line.text) != .orderedSame { found[lineKey(line)] = meaning }
        }
        return found
    }

    /// Whether the phone can translate this language (a code such as "ja") into its own, and whether the
    /// language pack is already there.
    static func availability(of code: String) async -> (supported: Bool, installed: Bool) {
        let status = await LanguageAvailability().status(from: Locale.Language(identifier: code), to: target)
        return (status != .unsupported, status == .installed)
    }

    static func configuration(for code: String) -> TranslationSession.Configuration {
        TranslationSession.Configuration(source: Locale.Language(identifier: code), target: target)
    }

    /// "Japanese and Hindi".
    static func names(_ codes: [String]) -> String {
        ListFormatter.localizedString(byJoining: codes.map { Locale.current.localizedString(forIdentifier: $0) ?? $0 })
    }

    #if DEBUG
    /// Invented lines and translations for the screenshot workflow, where the Translation framework can't run.
    static let previewLRC = """
    [00:00.00]<00:00.00>밤하늘 <00:00.40>아래 <00:01.00>우리 <00:01.60>둘이 <00:02.20>걸어<00:03.00>
    [00:03.00]<00:03.00>작은 <00:03.80>불빛이 <00:04.60>길을 <00:05.20>비춰<00:06.00>
    [00:06.00]<00:06.00>천천히 <00:07.00>가도 <00:08.00>괜찮아<00:09.00>
    [00:09.00]내일은 또 다른 노래
    [00:12.00]Oh, oh 함께라면
    """
    static let previewTranslations = [
        "밤하늘 아래 우리 둘이 걸어": "The two of us walk under the night sky",
        "작은 불빛이 길을 비춰": "A small light shines on the road",
        "천천히 가도 괜찮아": "It's fine if we go slowly",
        "내일은 또 다른 노래": "Tomorrow is another song",
        "Oh, oh 함께라면": "Oh, oh, if we're together",
    ]
    #endif
}
