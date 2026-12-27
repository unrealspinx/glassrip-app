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
check(shown.map(\.text) == ["", "Monday, yeah", "Hey", "Fast line", "Next", "", "Last (one) here"], "display: \(shown.map(\.text))")
check(shown.map(\.id) == Array(shown.indices), "display ids are positions")
check(shown[0].time == 0 && shown[0].pauseEnd == 11.6, "pause before the first line")
check(shown[1].backgroundText == "Whoa" && shown[1].background.isEmpty, "adlib without word times, capitalized")
check(shown[3].words.map(\.text) == ["Fast ", "line "] && shown[3].background.map(\.text) == ["Uh-", "uh"], "adlib words: \(shown[3])")
check(close(shown[3].background[0].start, 16.3) && close(shown[3].end ?? 0, 17), "overlapping adlib times")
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
check(voices.map(\.text) == ["", "Main line here", "Did you see", "That it is a song", "Yes right", "(Yeah) back to me",
                             "Ooh ahh", "Words of the verse", "sing"], "other voices: \(voices.map(\.text))")
check(voices.map(\.otherVoice) == [false, false, true, true, true, false, true, false, false], "other voice flags")
check(voices[6].words.map(\.text) == ["Ooh ", "ahh"], "brackets leave the word times: \(voices[6].words)")
check(voices[8].words.map(\.text) == ["sing"], "a section label leaves its words: \(voices[8].words)")
let unclosed = LRCParser.display(LRCParser.parse((0..<12).map { "[00:\(String(format: "%02d", $0 * 2)).00]\($0 == 0 ? "(" : "")line \($0)" }.joined(separator: "\n")))
check(unclosed.filter(\.otherVoice).count == 9, "a bracket that never closes covers a few lines only: \(unclosed.filter(\.otherVoice).count)")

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

if failures > 0 {
    print("\(failures) LRC parser check(s) failed")
    exit(1)
}
print("All LRC parser checks passed")
