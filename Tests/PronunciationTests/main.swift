// Compiled together with GlassRip/Pronunciation.swift by the build workflow:
//   xcrun swiftc GlassRip/Pronunciation.swift Tests/PronunciationTests/main.swift -o pron-tests && ./pron-tests
import Foundation

var failures = 0
func check(_ got: String?, _ want: String, _ label: String) {
    if got == want { print("PASS \(label): \(want)") } else { print("FAIL \(label): got \(got ?? "nil"), want \(want)"); failures += 1 }
}
func show(_ line: String, _ language: LyricsLanguage) {
    let words = Pronunciation.words(in: line, language: language)
    print("PROBE \(language.rawValue): " + words.map { "\($0.text)[\($0.reading ?? "-")]" }.joined(separator: " "))
}

// Korean, with Apple Music's readings for these words.
check(Pronunciation.korean("나른해진"), "na reun hae jin", "ko")
check(Pronunciation.korean("벗어나진"), "beo seo na jin", "ko liaison")
check(Pronunciation.korean("빗은"), "bi seun", "ko liaison")
check(Pronunciation.korean("헝클어질수록"), "heong keu reo jil su rok", "ko")
check(Pronunciation.korean("머리가"), "meo ri ga", "ko")
check(Pronunciation.korean("순간"), "sun gan", "ko")
check(Pronunciation.korean("Oh,") ?? "nil", "nil", "ko latin word")  // no Hangul: no reading
check(Pronunciation.words(in: "이 순간 Oh", language: .korean).map { $0.reading ?? "-" }.joined(separator: "|"), "i|sun gan|-", "ko words")

// Language detection by script.
check(LyricsLanguage.detect("나른해진 이 순간\nOh, oh baby you know")?.rawValue, "ko", "detect ko with English")
check(LyricsLanguage.detect("そんな質問 よくあるよね\nお決まりの台詞")?.rawValue, "ja", "detect ja")
check(LyricsLanguage.detect("我爱你 你爱我")?.rawValue.prefix(2).description, "zh", "detect zh")
check(LyricsLanguage.detect("حبيبي يا نور العين")?.rawValue, "ar", "detect ar")
check(LyricsLanguage.detect("तेरे बिना ज़िंदगी से कोई")?.rawValue, "hi", "detect hi")
check(LyricsLanguage.detect("En esta solo queda irme un día y solamente verte en el atardecer")?.rawValue, "es", "detect es")
check(LyricsLanguage.detect("Je ne regrette rien, ni le bien qu'on m'a fait, ni le mal")?.rawValue, "fr", "detect fr")
check(LyricsLanguage.detect("I've been on my own thing, now I'm so really rich") == nil ? "none" : "some", "none", "English is not offered")

// What the system gives for the other languages (printed, then judged by eye in the log).
show("そんな質問 よくあるよね", .japanese)
show("お決まりの台詞に聴こえるかも", .japanese)
show("我爱你，你爱我", .simplifiedChinese)
show("तेरे बिना ज़िंदगी से कोई शिकवा", .hindi)
show("حبيبي يا نور العين", .arabic)
check(Pronunciation.hindi("बिन"), "bin", "hi final vowel dropped")
check(Pronunciation.hindi("तेरे"), "tere", "hi")
check(Pronunciation.hindi("कोई"), "koi", "hi without apostrophe")
check(Pronunciation.words(in: "そんな質問", language: .japanese).compactMap(\.reading).joined(separator: " "), "sonna shitsumon", "ja without apostrophe")

// A song in several languages: every line keeps its own (invented lines).
let mixed = LyricsLanguage.perLine(["今日は雨が降る", "午後三時", "Oh, oh 함께라면", "मैं घर जा रहा हूँ", "ਮੈਂ ਘਰ ਜਾ ਰਿਹਾ ਹਾਂ",
                                    "I walk along the river every single day", "Woah", "...", ""])
check(mixed["今日は雨が降る"], "ja", "per line ja")
check(mixed["午後三時"], "ja", "per line kanji only in a Japanese song")
check(mixed["Oh, oh 함께라면"], "ko", "per line ko beside English words")
check(mixed["मैं घर जा रहा हूँ"], "hi", "per line hi")
check(mixed["ਮੈਂ ਘਰ ਜਾ ਰਿਹਾ ਹਾਂ"], "pa", "per line pa")
check(mixed["I walk along the river every single day"], "en", "per line en")
check(mixed["Woah"], "en", "per line short line takes the usual language")
check(mixed["..."] ?? "none", "none", "per line no letters")
check(LyricsLanguage.perLine(["我爱你 你爱我"])["我爱你 你爱我"].map { String($0.prefix(2)) }, "zh", "per line zh")
print("PROBE es in an English song: " + (LyricsLanguage.perLine(["Quiero bailar contigo toda la noche bajo las estrellas", "I walk along the river every single day", "Take me home tonight, we can dance"])["Quiero bailar contigo toda la noche bajo las estrellas"] ?? "nil"))

if failures > 0 { print("\(failures) failed"); exit(1) }
print("all pronunciation checks passed")
