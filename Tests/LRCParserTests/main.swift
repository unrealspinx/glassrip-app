// Compiled together with GlassRip/LRCParser.swift by the build workflow:
//   xcrun swiftc GlassRip/LRCParser.swift Tests/LRCParserTests/main.swift -o lrc-tests && ./lrc-tests
import Foundation

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}
func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.0001 }

// Basic timestamps, precision variants and sorting.
let basic = LRCParser.parse("""
[ti:Invented Song]
[ar:Nobody]
[00:10.50]Third
[00:01]First
[00:05.5]Second
[01:02.345]Fourth
[00:07:25]Colon fraction
""")
check(basic.map(\.text) == ["First", "Second", "Colon fraction", "Third", "Fourth"], "sorted text: \(basic.map(\.text))")
check(close(basic[0].time, 1) && close(basic[1].time, 5.5) && close(basic[2].time, 7.25), "fractions: \(basic.map(\.time))")
check(close(basic[4].time, 62.345), "three-digit fraction")
check(basic.map(\.id) == Array(0..<basic.count), "ids follow sorted order")

// Several timestamps on one line become several entries.
let chorus = LRCParser.parse("[00:20.00][00:40.00]Chorus line\n[00:30.00]Verse")
check(chorus.map(\.text) == ["Chorus line", "Verse", "Chorus line"], "multiple timestamps: \(chorus.map(\.text))")

// Offset tag: positive offset shows lyrics earlier; never below zero.
let shifted = LRCParser.parse("[offset:+500]\n[00:02.00]A\n[00:00.20]B")
check(close(shifted[0].time, 0) && close(shifted[1].time, 1.5), "offset: \(shifted.map(\.time))")
let negative = LRCParser.parse("[00:02.00]A\n[offset:-1000]")
check(close(negative[0].time, 3), "negative offset applies wherever the tag is")

// Malformed input never crashes and is skipped.
let messy = LRCParser.parse("""
plain line without time
[00:61.00]bad seconds
[aa:10.00]bad minutes
[00:10.0000]too precise
[00:1
[]
[00:03.00]Good <00:03.50>word <00:04.00>timing
[00:04.00]
""")
check(messy.map(\.text) == ["Good word timing", ""], "malformed skipped: \(messy.map(\.text))")
check(LRCParser.parse("").isEmpty && LRCParser.parse("no tags at all").isEmpty, "empty input")
check(LRCParser.parse("\r\n[00:01.00]Windows line\r\n").first?.text == "Windows line", "CRLF")

// Current-line lookup.
let lines = LRCParser.parse("[00:01.00]a\n[00:02.00]b\n[00:03.00]c")
check(LRCParser.index(of: lines, at: 0.5) == nil, "before first line")
check(LRCParser.index(of: lines, at: 1.0) == 0, "exactly on first")
check(LRCParser.index(of: lines, at: 2.7) == 1, "between lines")
check(LRCParser.index(of: lines, at: 99) == 2, "after last line")
check(LRCParser.index(of: [], at: 5) == nil, "no lines")

// Word times: pauses, syllables, spaces and offsets.
let timed = LRCParser.parse("""
[offset:+500]
[00:10.000]<00:10.000>Hel<00:10.200>lo <00:10.500><00:11.000>world<00:12.000>
[00:14.00]Only a line
[00:16.00]Half <00:16.50>timed <00:17.00>line
[00:18.00][00:20.00]<00:18.00>Twice<00:18.50>
""")
check(timed.map(\.text) == ["Hello world", "Only a line", "Half timed line", "Twice", "Twice"], "word line text: \(timed.map(\.text))")
check(timed[0].words.map(\.text) == ["Hel", "lo ", "world"], "words: \(timed[0].words)")
check(close(timed[0].words[1].end, 10) && close(timed[0].words[2].start, 10.5) && close(timed[0].words[2].end, 11.5), "word times: \(timed[0].words)")
check(timed[1...].allSatisfy { $0.words.isEmpty }, "lines without complete word times have none")
check(LRCParser.wrapGroups(timed[0].words).map { $0.map(\.text) } == [["Hel", "lo "], ["world"]], "syllables wrap together")

let japanese = LRCParser.parse("[00:01.00]<00:01.00>夜<00:02.00>だけ<00:04.00>ど <00:05.00>君<00:06.00>")[0]
check(LRCParser.wrapGroups(japanese.words).count == 4, "Japanese may break anywhere")
let arabic = [LyricWord(text: "حب", start: 1, end: 2), LyricWord(text: "يبي ", start: 2, end: 3), LyricWord(text: "يا", start: 3, end: 4)]
check(LRCParser.wrapGroups(arabic).map { $0.map(\.text) } == [["حبيبي "], ["يا"]], "Arabic letters stay joined")

// The same letters split another way keep their times.
if let parts = LRCParser.times(of: ["夜", "だけど", "君"], in: japanese.words) {
    check(close(parts[1].start, 2) && close(parts[1].end, 5) && close(parts[2].start, 5), "times of parts: \(parts)")
} else {
    check(false, "times of parts missing")
}
check(LRCParser.times(of: ["夜", "だけ"], in: japanese.words) == nil && LRCParser.times(of: ["朝"], in: japanese.words) == nil, "different letters")

// Adlibs move under their line, and pauses appear where nobody sings.
let shown = LRCParser.display(LRCParser.parse("""
[00:11.60]Monday, yeah (whoa)
[00:14.60](Hey)
[00:16.00]<00:16.000>Fast <00:16.200>line <00:16.500><00:16.300>(uh-<00:16.600>uh)<00:17.000>
[00:16.55]<00:16.550>Next<00:16.900>
[00:20.00]
[00:30.00]Last (one) here
"""))
check(shown.map(\.text) == ["", "Monday, yeah", "Hey", "Fast line", "Next", "", "Last here"], "display: \(shown.map(\.text))")
check(shown.map(\.id) == Array(shown.indices), "display ids are positions")
check(shown[0].time == 0 && shown[0].pauseEnd == 11.6, "pause before the first line")
check(shown[1].backgroundText == "Whoa" && shown[1].background.isEmpty, "adlib without word times, capitalized")
check(shown[3].words.map(\.text) == ["Fast ", "line "] && shown[3].background.map(\.text) == ["Uh-", "uh"], "adlib words: \(shown[3])")
check(close(shown[3].background[0].start, 16.3) && close(shown[3].end ?? 0, 17), "overlapping adlib times")
check(shown[6].backgroundText == "One", "an adlib in the middle of a line")
check(shown[5].pauseEnd == 30 && close(shown[5].time, 17), "pause between lines: \(shown[5])")
check(LRCParser.currentIndex(of: shown, at: 16.45) == 3, "a line stays until its last word ends")
check(LRCParser.currentIndex(of: shown, at: 16.56) == 4 && LRCParser.stillSung(in: shown, before: 4, at: 16.56) == [3], "overlapping lines")
check(LRCParser.currentIndex(of: shown, at: 11.5) == 1, "a line after a pause comes a moment early")
check(LRCParser.display([]).isEmpty, "display of no lines")

// An adlib the word times leave out is sung after its line's words, before the next line.
let sample = LRCParser.display(LRCParser.parse("""
[00:32.924]<00:32.924>Sit <00:33.129>down <00:34.450>down <00:34.950>(I see a tree)<00:34.950>
[00:37.500]<00:37.500>Rainy <00:38.000>the <00:38.500>day<00:39.000>
"""))
let untimed = sample[1]
check(untimed.text == "Sit down down" && untimed.background.map(\.text) == ["I ", "see ", "a ", "tree"], "untimed adlib words: \(untimed)")
check(close(untimed.background[0].start, 34.95) && close(untimed.background[3].end, 37.45), "untimed adlib fills the gap after its line")
let tight = LRCParser.display(LRCParser.parse("[00:21.00]<00:21.000>We <00:22.000>could <00:23.000>(look up high)<00:23.000>\n[00:23.30]Next"))[1]
check(close(tight.background[0].start, 23) && close(tight.end ?? 0, 23.9), "a short gap still gives the adlib time: \(tight)")
check(LRCParser.capitalized("(yeah)") == "(Yeah)" && LRCParser.capitalized("Ooh") == "Ooh" && LRCParser.capitalized("¡ay") == "¡Ay", "capitals")

// A line in brackets, even one running over several lines, is another voice: the other side, no brackets.
let voices = LRCParser.display(LRCParser.parse("""
[00:10.00]Main line here
[00:12.00](did you see
[00:13.00]That it is a song
[00:14.00]Yes right)
[00:16.00](Yeah) back to me
[00:18.00]<00:18.000>(Ooh <00:18.500>ahh)<00:19.000>
[00:20.00]Verse 1: Words of the verse
[00:22.00]<00:22.000>Pre-Chorus <00:22.400>2: <00:22.800>sing<00:23.000>
"""))
check(voices.map(\.text) == ["", "Main line here", "Did you see", "That it is a song", "Yes right", "Back to me",
                             "Ooh ahh", "Words of the verse", "sing"], "other voices: \(voices.map(\.text))")
check(voices.map(\.otherVoice) == [false, false, true, true, true, false, true, false, false], "other voice flags")
check(voices[5].backgroundText == "Yeah", "an adlib before the words")
check(voices[6].words.map(\.text) == ["Ooh ", "ahh"], "brackets leave the word times: \(voices[6].words)")
check(voices[8].words.map(\.text) == ["sing"], "a section label leaves its words: \(voices[8].words)")
let unclosed = LRCParser.display(LRCParser.parse((0..<12).map { "[00:\(String(format: "%02d", $0 * 2)).00]\($0 == 0 ? "(" : "")line \($0)" }.joined(separator: "\n")))
check(unclosed.filter(\.otherVoice).count == 9, "a bracket that never closes covers a few lines only: \(unclosed.filter(\.otherVoice).count)")

// Brackets anywhere in a line are adlibs, with their own times; the main words close up around them.
let inner = LRCParser.display(LRCParser.parse("""
[00:01.00]<00:01.000>Take <00:01.200>a <00:01.400>seat, <00:01.600>won't <00:01.800>you? <00:02.000>(Yeah) <00:02.300>Look <00:02.500>around<00:03.000>
[00:04.00]<00:04.000>(Hey) <00:04.300>on <00:04.500>your <00:04.700>way, <00:04.900>friend <00:05.100>(what?), <00:05.300>she <00:05.500>said (no <00:05.700>way)<00:06.000>
[00:07.00]On your way, friend (what?), she said (no)
"""))
check(inner.map(\.text) == ["Take a seat, won't you? Look around", "On your way, friend, she said", "On your way, friend, she said"],
      "words around adlibs: \(inner.map(\.text))")
check(inner.map(\.backgroundText) == ["Yeah", "Hey What? No way", "What? No"], "adlibs in a line: \(inner.map(\.backgroundText))")
check(inner[0].words.map(\.text) == ["Take ", "a ", "seat, ", "won't ", "you? ", "Look ", "around"] && close(inner[0].background[0].start, 2)
      && close(inner[0].words[5].start, 2.3), "times around an adlib: \(inner[0])")
check(inner[1].words.map(\.text) == ["On ", "your ", "way, ", "friend, ", "she ", "said "], "a loose comma: \(inner[1].words.map(\.text))")
check(inner[1].background.map(\.text) == ["Hey ", "What? ", "No ", "way"], "adlib words: \(inner[1].background.map(\.text))")
check(inner.allSatisfy { LRCParser.times(of: $0.text.components(separatedBy: " "), in: $0.words) != nil || $0.words.isEmpty },
      "the text and its words have the same letters")

// Brackets inside another voice's brackets are that voice's adlibs, and a comma on both sides of a bracket stays one.
let nested = LRCParser.display(LRCParser.parse("""
[00:01.00]<00:01.000>(I <00:01.200>know <00:01.400>the <00:01.600>way <00:01.800>you <00:02.000>go <00:02.400>(Go))<00:03.000>
[00:04.00]<00:04.000>((Again))<00:05.000>
[00:06.00]<00:06.000>Take <00:06.200>an <00:06.400>hour, <00:06.600>(I <00:06.800>said <00:07.000>wait, <00:07.200>ha), <00:07.400>yeah<00:08.000>
[00:09.00](One line (one)
[00:10.00]And the next (two))
[00:12.00]Leave it there, (now). Good
"""))
check(nested.map(\.text) == ["I know the way you go", "Again", "Take an hour, yeah", "One line", "And the next", "Leave it there. Good"],
      "nested brackets: \(nested.map(\.text))")
check(nested.map(\.backgroundText) == ["Go", "", "I said wait, ha", "One", "Two", "Now"], "nested adlibs: \(nested.map(\.backgroundText))")
check(nested.map(\.otherVoice) == [true, true, false, true, true, false], "nested voices: \(nested.map(\.otherVoice))")
check(nested[0].words.map(\.text) == ["I ", "know ", "the ", "way ", "you ", "go "] && nested[0].background.map(\.text) == ["Go"]
      && close(nested[0].background[0].start, 2.4), "a nested adlib keeps its time: \(nested[0])")
check(nested[2].words.map(\.text) == ["Take ", "an ", "hour, ", "yeah"], "one comma around a bracket: \(nested[2].words.map(\.text))")

// A word repeated after hyphens wraps there, and a very long word between syllables.
func syllables(_ texts: [String]) -> [LyricWord] {
    texts.enumerated().map { LyricWord(text: $0.element, start: Double($0.offset), end: Double($0.offset) + 1) }
}
check(LRCParser.wrapGroups(syllables(["Bra-", "vo-", "vo-", "vo ", "now"])).map { $0.map(\.text) } == [["Bra-"], ["vo-"], ["vo-"], ["vo "], ["now"]],
      "hyphens may end a row")
check(LRCParser.wrapGroups(syllables(["super", "cali", "fragi", "listic", "expi"])).map(\.count) == [3, 2], "a long word breaks between syllables")

// Sung Spanish, written out for the on-device translation only.
check(SpanishSlang.written("Se va con to' los que andan pa' la calle") == "Se va con todo los que andan para la calle", "short forms")
check(SpanishSlang.written("Después de lo' partie', to'a la noche") == "Después de los parties, toda la noche", "a dropped s")
check(SpanishSlang.written("Ya he llegao, Na’ de na’") == "Ya he llegado, Nada de nada", "a dropped d, and capitals")
check(SpanishSlang.written("Bilbao y cacao") == "Bilbao y cacao", "words that really end that way")

// Kugou: full-width brackets, part labels, and a bracket whose opening the first time round is missing.
let kugou = LRCParser.display(LRCParser.parse("""
[00:00.00]Can you see it
[00:03.40]That it is a morning
[00:04.50]Oh yes）
[00:06.70]Main words of the line
[00:19.40]（Can you see it
[00:20.10]That it is a morning
[00:23.70]Oh yes）
[00:24.70]Chorus 2: Singer & （sample）
[00:26.00][Verse 1]
[00:27.00]First words of the verse
"""))
let sung = kugou.filter { !$0.text.isEmpty }
check(sung.map(\.text) == ["Can you see it", "That it is a morning", "Oh yes", "Main words of the line",
                           "Can you see it", "That it is a morning", "Oh yes", "First words of the verse"],
      "chorus text: \(sung.map(\.text))")
check(sung.map(\.otherVoice) == [true, true, true, false, true, true, true, false], "chorus voices: \(sung.map(\.otherVoice))")
check(LRCParser.isPartLabel("Hook: Singer") && LRCParser.isPartLabel("Outro (Singer)") && !LRCParser.isPartLabel("Verse 1: First words of the verse")
      && !LRCParser.isPartLabel("Hooked on a feeling") && !LRCParser.isPartLabel("Verse 1: Let's go")
      && !LRCParser.isPartLabel("Pre-Chorus 2: sing") && !LRCParser.isPartLabel("Hook - line and sinker")
      && LRCParser.isPartLabel("[Hook: Name]") && LRCParser.isPartLabel("Chorus:"), "part labels")

// Backslashes a source leaves before quotes aren't part of the words.
let slashed = LRCParser.parse(#"[00:01.00]<00:01.000>I\'m <00:01.500>here<00:02.000>"#)
check(slashed[0].text == "I'm here" && slashed[0].words.first?.text == "I'm ", "stray backslashes: \(slashed)")

// A lower-case "i" on its own is written "I" in English lyrics, but not inside a word split into syllables.
let small = LRCParser.display(LRCParser.parse("""
[00:01.00]<00:01.000>i <00:01.200>know <00:01.400>i'm <00:01.600>the <00:01.800>del<00:02.000>i<00:02.200>cious <00:02.400>one<00:02.600>
[00:03.00]you know i do
"""))
check(small[0].text == "I know I'm the delicious one" && small[0].words.map(\.text) == ["I ", "know ", "I'm ", "the ", "del", "i", "cious ", "one"],
      "capital I: \(small[0])")
check(small[1].text == "you know I do", "capital I without word times: \(small[1].text)")
check(LRCParser.display(LRCParser.parse("[00:01.00]Tu i ja"))[0].text == "Tu i ja", "i is a word in Polish")

// A translation lights up at the pace of the singing: half of its letters when half of the line's are sung.
let paced = LRCParser.translated("one two", following: [LyricWord(text: "abc ", start: 1, end: 2), LyricWord(text: "def", start: 5, end: 6)])
check(paced.map(\.text) == ["one ", "two "] && close(paced[0].start, 1) && close(paced[0].end, 2)
      && close(paced[1].start, 5) && close(paced[1].end, 6), "translation keeps the pause: \(paced)")
let uneven = LRCParser.translated("a bbb", following: [LyricWord(text: "xy", start: 0, end: 2)])
check(close(uneven[0].end, 0.5) && close(uneven[1].start, 0.5) && close(uneven[1].end, 2), "translation by letters: \(uneven)")
check(LRCParser.translated("夜の 空", following: paced).map(\.text) == ["夜", "の ", "空 "], "a translation without spaces, letter by letter")
check(LRCParser.translated("one", following: []).isEmpty && LRCParser.translated(" ", following: paced).isEmpty, "nothing to follow or to show")
check(["Yeah", "Oh, oh", "Brr", "Ey, yeah", "", "Skrrt", "¡Wuh!"].allSatisfy(LRCParser.isFiller), "adlibs that are only sounds")
check(!["¿Me sigue'?", "Ya", "No", "Yeah, mami", "A"].contains(where: LRCParser.isFiller), "adlibs with words")

// Lyrics of the whole song on a snippet of it
let wholeSong = "[00:01.00] First\n[01:10.00]<01:10.00>Later <01:11.00>on<01:12.00>\n[02:03.80]\n"
check(!LRCParser.fits(wholeSong, duration: 24), "lyrics that go on after a snippet's end")
check(LRCParser.fits(wholeSong, duration: 136), "lyrics that end with the song")
check(LRCParser.fits(wholeSong, duration: 120), "a last line slightly late")
check(LRCParser.fits(wholeSong, duration: nil) && LRCParser.fits("No times [here]", duration: 24), "nothing to compare")

if failures > 0 {
    print("\(failures) LRC parser check(s) failed")
    exit(1)
}
print("All LRC parser checks passed")
