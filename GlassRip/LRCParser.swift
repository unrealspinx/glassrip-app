import Foundation

/// A word, or a syllable of one, with the time it is sung. A space at the end of `text` ends the word.
struct LyricWord: Hashable {
    var text: String
    var start: TimeInterval
    var end: TimeInterval
}

/// One timed lyric line. `words` is empty when only the line's time is known.
struct LyricLine: Identifiable, Hashable {
    let id: Int
    let time: TimeInterval
    var text: String
    var words: [LyricWord] = []
    /// Adlibs, shown smaller under the line. Set by `LRCParser.display`.
    var background: [LyricWord] = []
    var backgroundText = ""
    /// Set for a stretch without singing: the time it ends. Such a line has no text.
    var pauseEnd: TimeInterval?
    /// Sung by another voice (a line in brackets): shown on the other side, as in Apple Music.
    var otherVoice = false

    /// When the last word ends, if the words have times.
    var end: TimeInterval? { (words + background).map(\.end).max() }
}

/// A small, forgiving LRC parser. Foundation only, so CI can test it outside the app.
///
/// Supports `[mm:ss]`, `[mm:ss.x]`, `[mm:ss.xx]`, `[mm:ss.xxx]` and `[mm:ss:xx]` timestamps,
/// several timestamps on one line, `[offset:±milliseconds]`, and enhanced-LRC word times:
/// `<00:12.34>Hello <00:12.80>world<00:13.20>`. Metadata tags and malformed lines are skipped.
enum LRCParser {
    /// False when the last line comes well after the song's end: the lyrics are for a longer version of it.
    static func fits(_ text: String, duration: TimeInterval?) -> Bool {
        guard let duration, duration > 0 else { return true }
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            guard line.hasPrefix("["), let end = line.firstIndex(of: "]") else { continue }
            let parts = line[line.index(after: line.startIndex)..<end].split(separator: ":", maxSplits: 1)
            guard parts.count == 2, let minutes = Double(parts[0]),
                  let seconds = Double(parts[1].replacingOccurrences(of: ":", with: ".")) else { continue }
            return minutes * 60 + seconds <= duration + 10
        }
        return true
    }

    static func parse(_ text: String) -> [LyricLine] {
        var offset: TimeInterval = 0
        var entries: [(time: TimeInterval, order: Int, text: String, words: [LyricWord])] = []

        for rawLine in text.components(separatedBy: .newlines) {
            var rest = Substring(ordinaryBrackets(unslashed(rawLine)).trimmingCharacters(in: .whitespaces))
            var times: [TimeInterval] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if let time = timestamp(tag) {
                    times.append(time)
                } else if let value = tagValue(tag, key: "offset"), let ms = Double(value) {
                    offset = ms / 1000
                }
                rest = rest[rest.index(after: close)...]
            }
            guard !times.isEmpty else { continue }
            let lyric = stripWordTimestamps(String(rest)).trimmingCharacters(in: .whitespaces)
            let words = times.count == 1 ? timedWords(String(rest)) : []  // word times belong to one place in the song
            for time in times {
                entries.append((time: time, order: entries.count, text: lyric, words: words))
            }
        }

        // A positive offset makes lyrics appear earlier.
        let sorted = entries
            .map { entry in
                let words = entry.words.map {
                    LyricWord(text: $0.text, start: max(0, $0.start - offset), end: max(0, $0.end - offset))
                }
                return (time: max(0, entry.time - offset), order: entry.order, text: entry.text, words: words)
            }
            .sorted { ($0.time, $0.order) < ($1.time, $1.order) }
        return sorted.enumerated().map {
            LyricLine(id: $0.offset, time: $0.element.time, text: $0.element.text, words: $0.element.words)
        }
    }

    /// Without the backslashes some sources leave before quotes, as in "I\\'m".
    static func unslashed(_ text: String) -> String {
        text.replacingOccurrences(of: #"\\+(?=['"’])"#, with: "", options: .regularExpression)
    }

    // MARK: Display

    /// The lines as the player shows them: adlibs apart from the main words, and a pause wherever nobody
    /// sings for a while. Ids are positions in the result.
    static func display(_ parsed: [LyricLine]) -> [LyricLine] {
        var result: [LyricLine] = []
        var sungUntil: TimeInterval = 0
        var isGuess = false  // the line before only has a start time
        func add(_ line: LyricLine) {
            result.append(LyricLine(id: result.count, time: line.time, text: line.text, words: line.words,
                                    background: line.background, backgroundText: line.backgroundText,
                                    pauseEnd: line.pauseEnd, otherVoice: line.otherVoice))
        }
        let parsed = otherVoices(parsed.filter { !isPartLabel($0.text) }.map(droppingSectionLabel))
        for (index, line) in parsed.enumerated() {
            if line.text.isEmpty || line.text == "♪" {  // the line before ends here
                if isGuess {
                    sungUntil = line.time
                    isGuess = false
                }
                continue
            }
            if line.time - sungUntil >= (isGuess ? 8 : 5) {
                add(LyricLine(id: 0, time: sungUntil, text: "", pauseEnd: line.time))
            }
            let next = parsed[(index + 1)...].first { $0.time > line.time }?.time
            add(separatingAdlibs(line, nextLine: next))
            if isGuess { sungUntil = min(sungUntil, line.time) }
            sungUntil = max(sungUntil, line.end ?? line.time + max(3, Double(line.text.count) * 0.12))
            isGuess = line.words.isEmpty
        }
        return capitalizingI(result)
    }

    /// "i drive" becomes "I drive": some sources write lyrics with a lower-case "i". Only in songs that read
    /// as English, since "i" is a word of its own in Italian and Polish.
    private static func capitalizingI(_ lines: [LyricLine]) -> [LyricLine] {
        let english: Set<Substring> = ["you", "the", "and", "your", "that", "with", "know", "what"]
        let found = lines.lazy.flatMap { $0.text.lowercased().split { !$0.isLetter } }.filter { english.contains($0) }
        guard found.prefix(2).count == 2 else { return lines }
        return lines.map { line in
            var line = line
            line.text = capitalI(line.text)
            line.backgroundText = capitalI(line.backgroundText)
            line.words = capitalI(line.words)
            line.background = capitalI(line.background)
            return line
        }
    }

    private static func capitalI(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?<![\p{L}\p{N}'’])i(?![\p{L}\p{N}])"#, with: "I", options: .regularExpression)
    }

    /// Looks at the words joined, so the "i" in a word split into syllables stays small.
    private static func capitalI(_ words: [LyricWord]) -> [LyricWord] {
        var rest = Substring(capitalI(words.map(\.text).joined()))
        return words.map { word in
            var word = word
            let count = word.text.unicodeScalars.count
            word.text = String(String.UnicodeScalarView(rest.unicodeScalars.prefix(count)))
            rest = Substring(rest.unicodeScalars.dropFirst(count))
            return word
        }
    }

    /// Moves what is in brackets, wherever it is in the line, to the line's background vocals:
    /// "You get a pass (yeah), don't you" becomes "You get a pass, don't you" with "Yeah" under it.
    private static func separatingAdlibs(_ line: LyricLine, nextLine: TimeInterval? = nil) -> LyricLine {
        guard line.text.contains("("), line.text.contains(")") else { return line }
        var main = ""
        var adlibs: [String] = []
        var depth = 0
        for character in line.text {
            if character == "(" {
                depth += 1
                if depth == 1 { adlibs.append("") }
            } else if character == ")" {
                depth = max(0, depth - 1)
            } else if depth > 0 {
                adlibs[adlibs.count - 1].append(character)
            } else {
                main.append(character)
            }
        }
        let startsWithAdlib = line.text.trimmingCharacters(in: .whitespaces).hasPrefix("(")
        main = tidied(main)
        if startsWithAdlib { main = capitalized(main) }
        adlibs = adlibs.map { capitalized($0.trimmingCharacters(in: .whitespaces)) }.filter(hasLetters)
        guard hasLetters(main), !adlibs.isEmpty else { return line }
        let adlib = adlibs.joined(separator: " ")

        var (words, background) = separatedWords(line.words)
        if startsWithAdlib, let first = words.first { words[0].text = capitalized(first.text) }
        if !background.isEmpty, background.allSatisfy({ $0.end - $0.start < 0.01 }), let start = words.last?.end {
            // Line lyrics write an adlib after the words it follows: it is sung once they end,
            // before the next line, so it lights up in that gap (or overlaps the next line a little).
            let count = Double(adlib.split(separator: " ").count)
            let gap = min((nextLine ?? start + 2.5) - start, 2.5)
            background = spread(adlib, from: start, to: start + max(gap, 0.3 * count))
        }
        return LyricLine(id: line.id, time: line.time, text: main, words: words,
                         background: background, backgroundText: adlib, otherVoice: line.otherVoice)
    }

    /// The words outside and inside brackets, each with its own times. A comma left after a bracket goes to the
    /// main word before it.
    private static func separatedWords(_ words: [LyricWord]) -> (main: [LyricWord], adlibs: [LyricWord]) {
        var main: [LyricWord] = []
        var adlibs: [LyricWord] = []
        var depth = 0
        func endWord(_ list: inout [LyricWord]) {
            if let last = list.last, !last.text.hasSuffix(" ") { list[list.count - 1].text += " " }
        }
        for word in words {
            var outside = ""
            var inside = ""
            var opens = false
            for character in word.text {
                if character == "(" {
                    if depth == 0 { opens = true }
                    depth += 1
                } else if character == ")" {
                    depth = max(0, depth - 1)
                } else if depth > 0 {
                    inside.append(character)
                } else {
                    outside.append(character)
                }
            }
            if hasLetters(inside) {
                if opens {
                    endWord(&adlibs)
                    endWord(&main)
                    inside = capitalized(inside)
                }
                if outside.hasSuffix(" "), !inside.hasSuffix(" ") { inside += " " }
                adlibs.append(LyricWord(text: inside, start: word.start, end: word.end))
            }
            if let last = main.last, outside.hasPrefix(",") || !hasLetters(outside) {
                let mark = String(outside.prefix { !$0.isLetter && !$0.isNumber }).trimmingCharacters(in: .whitespaces)
                if !mark.isEmpty { main[main.count - 1].text = closed(last.text.trimmingCharacters(in: .whitespaces), with: mark) + " " }
                outside = String(outside.drop { !$0.isLetter && !$0.isNumber })
            }
            if hasLetters(outside) { main.append(LyricWord(text: outside, start: word.start, end: word.end)) }
        }
        if let last = adlibs.last { adlibs[adlibs.count - 1].text = last.text.trimmingCharacters(in: .whitespaces) }
        return (main, adlibs)
    }

    /// A word with the mark that followed a bracket after it: "O," and "," stay "O,", and "friend," and "." become "friend.".
    private static func closed(_ word: String, with mark: String) -> String {
        if mark.hasPrefix(","), let end = word.last, ",.!?;:".contains(end) { return word + mark.dropFirst() }
        if word.hasSuffix(","), let first = mark.first, ".!?;:".contains(first) { return word.dropLast() + mark }
        return word + mark
    }

    /// Text that lost a part of itself, without the double spaces and loose or doubled commas that leaves.
    private static func tidied(_ text: String) -> String {
        let closed = text.replacingOccurrences(of: #"\s+([,.!?;:])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"([,.!?;:]),+"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #",([.!?;:])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return closed.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: #"^[,.;:]\s*"#, with: "", options: .regularExpression)
    }

    private static func hasLetters(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    /// A line in brackets, or inside a bracket that runs over several lines, is sung by another voice
    /// (a sample, a hook, a second singer). As in Apple Music it goes on the other side, without the brackets.
    /// "(Yeah) back to me" isn't one: the main voice sings after the bracket. Brackets inside the outer one stay:
    /// they are that voice's own adlibs, as in "(I know the way you go (go))".
    private static func otherVoices(_ lines: [LyricLine]) -> [LyricLine] {
        var openFor = 0  // lines a bracket still open may cover; a few at most, in case it never closes
        var voiced: [LyricLine] = lines.map { line in
            let text = line.text.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else {
                openFor = 0
                return line
            }
            let inside = openFor > 0
            var depth = inside ? 1 : 0
            var outside = false
            var strayClose = false  // a ")" whose "(" a source left out, as Kugou does: "Oh yes)"
            for character in text {
                if character == "(" {
                    depth += 1
                } else if character == ")" {
                    strayClose = strayClose || depth == 0
                    depth = max(0, depth - 1)
                } else if depth == 0, !character.isWhitespace {
                    outside = true
                }
            }
            let other = inside || (text.hasPrefix("(") && !outside) || (strayClose && !text.contains("("))
            openFor = !other || depth == 0 ? 0 : (inside ? openFor - 1 : 8)
            guard other else { return line }
            var level = inside ? 1 : 0
            func withoutOuter(_ text: String) -> String {
                text.filter { character in
                    if character == "(" {
                        level += 1
                        return level > 1
                    }
                    guard character == ")" else { return true }
                    level = max(0, level - 1)
                    return level > 0
                }
            }
            func plain(_ text: String) -> String { text.filter { $0 != "(" && $0 != ")" } }
            var voice = line
            voice.text = withoutOuter(text)
            level = inside ? 1 : 0
            voice.words = line.words.map { LyricWord(text: withoutOuter($0.text), start: $0.start, end: $0.end) }
            var nested = 0
            let hasMain = voice.text.contains { character in
                nested += character == "(" ? 1 : character == ")" ? -1 : 0
                return nested == 0 && (character.isLetter || character.isNumber)
            }
            if !hasMain || nested != 0 {  // all of it is in more brackets, or they don't match
                voice.text = plain(voice.text)
                voice.words = voice.words.map { LyricWord(text: plain($0.text), start: $0.start, end: $0.end) }
            }
            voice.text = capitalized(voice.text.trimmingCharacters(in: .whitespaces))
            voice.words = voice.words.filter { !isBlank(Substring($0.text)) }
            if let first = voice.words.first { voice.words[0].text = capitalized(first.text) }
            voice.otherVoice = true
            return voice
        }
        // The lines before a stray ")" are the same voice when that voice sings them, in brackets, elsewhere in
        // the song, as in Champion's opening lines.
        let known = Set(voiced.filter(\.otherVoice).map { comparable($0.text) })
        var changed = true
        while changed {
            changed = false
            for index in voiced.indices where !voiced[index].otherVoice && known.contains(comparable(voiced[index].text)) {
                let next = index + 1 < voiced.count && voiced[index + 1].otherVoice
                let before = index > 0 && voiced[index - 1].otherVoice
                if next || before {
                    voiced[index].text = capitalized(voiced[index].text)
                    voiced[index].otherVoice = true
                    changed = true
                }
            }
        }
        return voiced
    }

    private static func comparable(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Full-width brackets and colons, as Chinese sources write them, become ordinary ones.
    static func ordinaryBrackets(_ text: String) -> String {
        text.replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
            .replacingOccurrences(of: "［", with: "[").replacingOccurrences(of: "］", with: "]")
            .replacingOccurrences(of: "：", with: ":")
    }

    /// A line that only names a part of the song or who sings it: "Chorus 2: Singer & (sample)", "[Verse 1]", "Intro".
    static func isPartLabel(_ text: String) -> Bool {
        let text = text.trimmingCharacters(in: .whitespaces)
        let pattern = #"^[\[(]?\s*(pre-chorus|post-chorus|verse|chorus|hook|bridge|intro|outro|refrain|interlude|skit)(\s*\d+)?\s*(\([^)]*\))?\s*(:.*)?[\])]?$"#
        guard text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil else { return false }
        guard let colon = text.firstIndex(of: ":") else { return true }
        // "Verse 1: Let's go" keeps its words: only what surely names singers goes.
        let rest = text[text.index(after: colon)...].lowercased().trimmingCharacters(in: .whitespaces)
        let enclosed = (text.hasPrefix("[") && text.hasSuffix("]")) || (text.hasPrefix("(") && text.hasSuffix(")"))
        return rest.isEmpty || (rest.count <= 40 && (enclosed || rest.contains("&") || rest.contains("sample") || rest.contains("singer")))
    }

    /// "Verse 1: Words of the verse" becomes "Words of the verse": some sources glue a section's name to its line.
    private static func droppingSectionLabel(_ line: LyricLine) -> LyricLine {
        let text = line.text
        guard let colon = text.firstIndex(of: ":"), text.distance(from: text.startIndex, to: colon) <= 14 else { return line }
        let label = text[..<colon].lowercased().trimmingCharacters(in: .whitespaces)
        let names = ["pre-chorus", "post-chorus", "verse", "chorus", "hook", "bridge", "intro", "outro", "refrain", "interlude"]
        guard let name = names.first(where: { label.hasPrefix($0) }),
              label.dropFirst(name.count).allSatisfy({ $0 == " " || $0.isNumber }) else { return line }
        let rest = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !rest.isEmpty else { return line }
        var trimmed = line
        trimmed.text = rest
        if !line.words.isEmpty {
            let letters = text[...colon].filter { !$0.isWhitespace }.count
            var seen = 0
            var split = 0
            while split < line.words.count, seen < letters {
                seen += line.words[split].text.filter { !$0.isWhitespace }.count
                split += 1
            }
            guard seen == letters, split < line.words.count else { return line }
            trimmed.words = Array(line.words[split...])
        }
        return trimmed
    }

    /// Line lyrics often write adlibs in lower case; Apple Music starts them with a capital, as a line.
    static func capitalized(_ text: String) -> String {
        guard let first = text.firstIndex(where: \.isLetter), text[first].isLowercase else { return text }
        return text.replacingCharacters(in: first...first, with: String(text[first]).uppercased())
    }

    /// Times for an adlib that no source times: its words share the span evenly by length.
    private static func spread(_ text: String, from start: TimeInterval, to end: TimeInterval) -> [LyricWord] {
        let pieces = text.split(separator: " ").map(String.init)
        let total = Double(max(pieces.reduce(0) { $0 + $1.count }, 1))
        var at = start
        return pieces.enumerated().map { index, piece in
            let length = (end - start) * Double(piece.count) / total
            defer { at += length }
            return LyricWord(text: index < pieces.count - 1 ? piece + " " : piece, start: at, end: at + length)
        }
    }

    /// The line to show as current: the next one a moment early, but not while the last word is still sung.
    static func currentIndex(of lines: [LyricLine], at time: TimeInterval, lead: TimeInterval = 0.15) -> Int? {
        guard let next = index(of: lines, at: time + lead) else { return nil }
        if next > 0, lines[next].time > time, let end = lines[next - 1].end, end > time { return next - 1 }
        return next
    }

    /// Earlier lines whose words are still being sung after the next line has started.
    static func stillSung(in lines: [LyricLine], before index: Int?, at time: TimeInterval) -> Set<Int> {
        guard let index else { return [] }
        return Set((max(0, index - 3)..<index).filter { lines[$0].end.map { $0 > time } ?? false })
    }

    // MARK: Words

    /// The words of an enhanced-LRC line. Empty unless every word has a start and an end.
    private static func timedWords(_ text: String) -> [LyricWord] {
        var stamps: [(time: TimeInterval, range: Range<String.Index>)] = []
        var from = text.startIndex
        while let range = text.range(of: wordTimestamp, options: .regularExpression, range: from..<text.endIndex) {
            if let time = timestamp(text[range].dropFirst().dropLast()) { stamps.append((time: time, range: range)) }
            from = range.upperBound
        }
        guard stamps.count > 1, isBlank(text[..<stamps[0].range.lowerBound]) else { return [] }
        var words: [LyricWord] = []
        for (index, stamp) in stamps.enumerated() {
            let following = index + 1 < stamps.count ? stamps[index + 1] : nil
            let piece = text[stamp.range.upperBound..<(following?.range.lowerBound ?? text.endIndex)]
            if isBlank(piece) {
                if !piece.isEmpty, let last = words.last, !last.text.hasSuffix(" ") { words[words.count - 1].text += " " }
                continue
            }
            guard let next = following else { return [] }
            words.append(LyricWord(text: String(piece), start: stamp.time, end: max(stamp.time, next.time)))
        }
        return words
    }

    /// What stays together when a line wraps: the syllables of a word. Chinese and Japanese may break
    /// anywhere, and "ha-ha-ha-ha" after a hyphen; a word too long for a row breaks between syllables. Letters
    /// that join (Arabic, Hindi) become one piece, so they keep their shapes.
    static func wrapGroups(_ words: [LyricWord]) -> [[LyricWord]] {
        var groups: [[LyricWord]] = []
        var open = false
        for word in words {
            if open, let previous = groups.last?.last, !breaksAnywhere(previous.text), !breaksAnywhere(word.text),
               !endsWithHyphen(previous.text),
               joins(word.text) || (groups.last ?? []).reduce(word.text.count, { $0 + $1.text.count }) <= longestGroup {
                if joins(previous.text) && joins(word.text) {
                    groups[groups.count - 1] = [LyricWord(text: previous.text + word.text, start: previous.start, end: word.end)]
                } else {
                    groups[groups.count - 1].append(word)
                }
            } else {
                groups.append([word])
            }
            open = !word.text.hasSuffix(" ")
        }
        return groups
    }

    /// About as many letters as fit across the screen in the lyrics' size.
    private static let longestGroup = 16

    private static func endsWithHyphen(_ text: String) -> Bool {
        ["-", "\u{2010}", "\u{2011}", "–", "—"].contains { text.hasSuffix($0) }
    }

    /// The start and end of each part of the same line split differently, as the pronunciations are.
    /// Nil if the letters aren't the same.
    static func times(of parts: [String], in words: [LyricWord]) -> [(start: TimeInterval, end: TimeInterval)]? {
        let letters = letterTimes(of: words)
        var result: [(start: TimeInterval, end: TimeInterval)] = []
        var at = 0
        for part in parts {
            let characters = Array(part.filter { !$0.isWhitespace })
            guard !characters.isEmpty, at + characters.count <= letters.count,
                  zip(characters, letters[at...]).allSatisfy({ $0 == $1.character }) else { return nil }
            result.append((start: letters[at].start, end: letters[at + characters.count - 1].end))
            at += characters.count
        }
        return at == letters.count ? result : nil
    }

    /// Times for a translation's words: each lights up when the same share of the sung line has been sung. The two
    /// languages can order their words differently, so this follows the singing's pace, pauses too, not each word's meaning.
    static func translated(_ text: String, following words: [LyricWord]) -> [LyricWord] {
        let sung = letterTimes(of: words)
        // Languages written without spaces light up letter by letter, as their lines can break anywhere.
        let pieces = text.split(whereSeparator: \.isWhitespace).flatMap { word -> [String] in
            guard breaksAnywhere(String(word)) else { return [String(word) + " "] }
            let letters = word.map { String($0) }
            return Array(letters.dropLast()) + [letters[letters.count - 1] + " "]
        }
        let counts = pieces.map { piece in piece.filter { !$0.isWhitespace }.count }
        let total = counts.reduce(0, +)
        guard !sung.isEmpty, total > 0 else { return [] }
        var done = 0
        return zip(pieces, counts).map { piece, count in
            let from = Double(done * sung.count) / Double(total)
            done += count
            let to = Double(done * sung.count) / Double(total)
            let first = sung[min(Int(from), sung.count - 1)], last = sung[max(Int(to.rounded(.up)) - 1, 0)]
            return LyricWord(text: piece, start: first.start + (first.end - first.start) * (from - from.rounded(.down)),
                             end: last.end - (last.end - last.start) * (to.rounded(.up) - to))
        }
    }

    /// Only sounds ("Yeah, oh", "Brr", "Ey"), which have nothing to translate.
    static func isFiller(_ text: String) -> Bool {
        let sound = "^(y+e+a*h*|a+h+|e+[hy]+|o+h*|u+[hgn]+|w+[ou]+h*|wow|hey|b+r+|p+r+|s+k+r+t*|m+h*|(ja){2,}|(ha)+|(je){2,})$"
        return text.lowercased().split { !$0.isLetter }.allSatisfy { $0.range(of: sound, options: .regularExpression) != nil }
    }

    /// Each letter with its share of its word's time.
    private static func letterTimes(of words: [LyricWord]) -> [(character: Character, start: TimeInterval, end: TimeInterval)] {
        words.flatMap { word in
            let characters = word.text.filter { !$0.isWhitespace }
            let share = (word.end - word.start) / Double(max(characters.count, 1))
            return characters.enumerated().map { index, character in
                (character: character, start: word.start + share * Double(index), end: word.start + share * Double(index + 1))
            }
        }
    }

    private static func breaksAnywhere(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x3040...0x30FF).contains($0.value) || (0x3400...0x9FFF).contains($0.value) }
    }

    private static func joins(_ text: String) -> Bool {
        text.unicodeScalars.contains { (0x0600...0x06FF).contains($0.value) || (0x0900...0x097F).contains($0.value) }
    }

    private static func isBlank(_ text: Substring) -> Bool {
        text.allSatisfy(\.isWhitespace)
    }

    /// Index of the line being sung at `time`, or nil before the first line.
    static func index(of lines: [LyricLine], at time: TimeInterval) -> Int? {
        var low = 0
        var high = lines.count - 1
        var found: Int?
        while low <= high {
            let mid = (low + high) / 2
            if lines[mid].time <= time {
                found = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return found
    }

    static func timestamp<S: StringProtocol>(_ tag: S) -> TimeInterval? {
        let parts = String(tag).components(separatedBy: ":")
        guard parts.count == 2 || parts.count == 3, isDigits(parts[0]), let minutes = Int(parts[0]) else { return nil }
        var secondsText = parts[1]
        var fraction = parts.count == 3 ? parts[2] : ""
        if parts.count == 2, let dot = secondsText.firstIndex(of: ".") {
            fraction = String(secondsText[secondsText.index(after: dot)...])
            secondsText = String(secondsText[..<dot])
        }
        guard (1...2).contains(secondsText.count), isDigits(secondsText),
              let seconds = Int(secondsText), seconds < 60 else { return nil }
        var value = Double(minutes * 60 + seconds)
        if !fraction.isEmpty {
            guard fraction.count <= 3, isDigits(fraction), let part = Double("0." + fraction) else { return nil }
            value += part
        }
        return value
    }

    private static func isDigits(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func tagValue<S: StringProtocol>(_ tag: S, key: String) -> String? {
        let lower = tag.lowercased()
        guard lower.hasPrefix(key + ":") else { return nil }
        return String(lower.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespaces)
    }

    private static let wordTimestamp = #"<\d{1,3}:\d{2}(?:[.:]\d{1,3})?>"#

    private static func stripWordTimestamps(_ text: String) -> String {
        text.replacingOccurrences(of: wordTimestamp, with: "", options: .regularExpression)
    }
}

/// Written-out forms of the way Caribbean Spanish is sung ("pa'", "to'", "lo' partie'", "llegao"), which Apple's
/// on-device translation otherwise leaves as they are or takes for other words. Only used to translate: the lyrics
/// themselves keep the singer's words.
enum SpanishSlang {
    private static let words: [String: String] = [
        "pa": "para", "pa'": "para", "pal": "para el", "pa'l": "para el", "to'": "todo", "to": "todo", "toa": "toda", "to'a": "toda",
        "to's": "todos", "tos": "todos", "toas": "todas", "to'as": "todas", "na'": "nada", "na": "nada", "vo'a": "voy a", "vo'": "voy",
        "voa": "voy a", "e'": "es", "ere'": "eres", "'toy": "estoy", "toy": "estoy", "'tá": "está", "tá": "está", "ta'": "está",
        "'tás": "estás", "'tamo'": "estamos", "tamo'": "estamos", "tamo": "estamos", "'tán": "están", "nadien": "nadie",
        "vamo'": "vamos", "vamo": "vamos", "má'": "más", "ma'": "más", "despué'": "después", "entonce'": "entonces", "ve'": "ves", "da'": "das",
        "jevo": "novio", "jeva": "novia", "chavos": "dinero", "chavo'": "dinero", "corillo": "grupo de amigos",
        "janguear": "salir de fiesta", "jangueo": "fiesta", "bellaca": "excitada", "bellaco": "excitado", "bellaquera": "excitación",
        "perrear": "bailar pegados", "perreo": "baile pegado", "gata": "chica", "gatas": "chicas", "gata'": "chicas",
        "guagua": "camioneta", "chingar": "tener sexo", "chingando": "teniendo sexo",
    ]
    private static let kept: Set<String> = ["cacao", "bacalao", "bilbao", "nao", "tao"]

    static func written(_ text: String) -> String {
        let plain = text.replacingOccurrences(of: "’", with: "'")
        guard let pattern = try? NSRegularExpression(pattern: #"'?[\p{L}]+(?:'[\p{L}]+)*'?"#) else { return plain }
        var result = plain
        for match in pattern.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)).reversed() {
            guard let range = Range(match.range, in: plain), let there = Range(match.range, in: result) else { continue }
            let word = String(plain[range])
            let full = expanded(word)
            if full != word { result.replaceSubrange(there, with: full) }
        }
        return result
    }

    private static func expanded(_ word: String) -> String {
        let lower = word.lowercased()
        var full = words[lower]
        if full == nil, !kept.contains(lower) {
            if lower.hasSuffix("ao"), lower.count > 3 {
                full = String(lower.dropLast(2)) + "ado"  // llegao, pegao
            } else if lower.hasSuffix("ao'"), lower.count > 4 {
                full = String(lower.dropLast(3)) + "ados"
            } else if lower.hasSuffix("'"), let vowel = lower.dropLast().last, "aeiouáéíóú".contains(vowel) {
                full = String(lower.dropLast()) + "s"  // lo' partie'
            }
        }
        guard let full else { return word }
        return word.first?.isUppercase == true ? full.prefix(1).uppercased() + full.dropFirst() : full
    }
}
