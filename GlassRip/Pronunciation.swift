import Foundation
import NaturalLanguage

/// Languages the lyrics view can translate from. Japanese, Korean, Chinese, Arabic and Hindi also get a
/// pronunciation line in Latin letters; Spanish and French are already written in Latin letters.
enum LyricsLanguage: String {
    case japanese = "ja", korean = "ko", simplifiedChinese = "zh-Hans", traditionalChinese = "zh-Hant"
    case spanish = "es", french = "fr", arabic = "ar", hindi = "hi"

    var hasPronunciation: Bool { self != .spanish && self != .french }
    var isRightToLeft: Bool { self == .arabic }
    /// Two-letter code, to compare with the phone's language.
    var baseCode: String { String(rawValue.prefix(2)) }

    /// Judges the whole song by its script first, so a K-pop song with English lines stays Korean
    /// and a Japanese line written only in kanji isn't taken for Chinese.
    static func detect(_ text: String) -> LyricsLanguage? {
        var kana = 0, hangul = 0, han = 0, arabic = 0, devanagari = 0, latin = 0
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: kana += 1
            case 0xAC00...0xD7A3, 0x1100...0x11FF, 0x3130...0x318F: hangul += 1
            case 0x4E00...0x9FFF, 0x3400...0x4DBF: han += 1
            case 0x0600...0x06FF, 0x0750...0x077F: arabic += 1
            case 0x0900...0x097F: devanagari += 1
            case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F: latin += 1
            default: break
            }
        }
        let letters = kana + hangul + han + arabic + devanagari + latin
        guard letters > 0 else { return nil }
        let share = { (count: Int) in Double(count) / Double(letters) }
        if share(hangul) >= 0.15 { return .korean }
        if kana > 0, share(kana + han) >= 0.15 { return .japanese }
        if share(han) >= 0.15 {
            let recognizer = NLLanguageRecognizer()
            recognizer.languageConstraints = [.simplifiedChinese, .traditionalChinese]
            recognizer.processString(text)
            return recognizer.dominantLanguage == .traditionalChinese ? .traditionalChinese : .simplifiedChinese
        }
        if share(arabic) >= 0.15 { return .arabic }
        if share(devanagari) >= 0.15 { return .hindi }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let guesses = recognizer.languageHypotheses(withMaximum: 3)
        if let (language, confidence) = guesses.max(by: { $0.value < $1.value }), confidence > 0.6 {
            if language == .spanish { return .spanish }
            if language == .french { return .french }
        }
        return nil
    }
}

/// Splits a lyric line into words, each with its reading in Latin letters when it has one.
enum Pronunciation {
    struct Word: Equatable {
        var text: String
        var reading: String?
    }

    static func words(in line: String, language: LyricsLanguage) -> [Word] {
        switch language {
        case .japanese: tokens(line, locale: "ja")
        case .simplifiedChinese: tokens(line, locale: "zh-Hans")
        case .traditionalChinese: tokens(line, locale: "zh-Hant")
        case .korean: spaced(line, korean)
        case .hindi: spaced(line, hindi)
        case .arabic: spaced(line, arabic)
        case .spanish, .french: spaced(line) { _ in nil }
        }
    }

    private static func spaced(_ line: String, _ reading: (String) -> String?) -> [Word] {
        line.split(whereSeparator: \.isWhitespace).map { Word(text: String($0), reading: reading(String($0))) }
    }

    /// Japanese and Chinese have no spaces: the system tokenizer finds the words and their readings
    /// (romaji with each word's own reading, or pinyin with tones).
    private static func tokens(_ line: String, locale: String) -> [Word] {
        let text = line as NSString
        let tokenizer = CFStringTokenizerCreate(nil, line as CFString, CFRange(location: 0, length: text.length),
                                                kCFStringTokenizerUnitWord, Locale(identifier: locale) as CFLocale)
        var words: [Word] = []
        var end = 0
        func attach(_ gap: String) {  // punctuation stays with the word before it
            let gap = gap.trimmingCharacters(in: .whitespaces)
            guard !gap.isEmpty else { return }
            if words.isEmpty { words.append(Word(text: gap)) } else { words[words.count - 1].text += gap }
        }
        while CFStringTokenizerAdvanceToNextToken(tokenizer).rawValue != 0 {
            let range = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            guard range.location >= end else { continue }
            attach(text.substring(with: NSRange(location: end, length: range.location - end)))
            let piece = text.substring(with: NSRange(location: range.location, length: range.length))
            var reading: String?
            if piece.unicodeScalars.contains(where: isCJK) {
                reading = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String
                reading = reading?.replacingOccurrences(of: "'", with: "")  // "son'na" reads better as "sonna"
            }
            words.append(Word(text: piece, reading: reading?.isEmpty == true ? nil : reading))
            end = range.location + range.length
        }
        attach(text.substring(from: end))
        return words
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F, 0x4E00...0x9FFF, 0x3400...0x4DBF: true
        default: false
        }
    }

    // MARK: Korean (Revised Romanization, syllables apart, a final consonant carried onto a following vowel)

    private static let initials = ["g", "kk", "n", "d", "tt", "r", "m", "b", "pp", "s", "ss", "", "j", "jj", "ch", "k", "t", "p", "h"]
    private static let medials = ["a", "ae", "ya", "yae", "eo", "e", "yeo", "ye", "o", "wa", "wae", "oe", "yo", "u", "wo", "we", "wi", "yu", "eu", "ui", "i"]
    /// How each of the 27 finals sounds before a consonant or at the end.
    private static let finals = ["", "k", "k", "k", "n", "n", "n", "t", "l", "k", "m", "l", "l", "l", "p", "l", "m", "p", "p", "t", "t", "ng", "t", "t", "k", "t", "p", "t"]
    /// Before a silent ㅇ: what stays, and what moves to start the next syllable.
    private static let carried: [(stays: String, moves: String)] = [
        ("", ""), ("", "g"), ("", "kk"), ("k", "s"), ("", "n"), ("n", "j"), ("n", ""), ("", "d"), ("", "r"),
        ("l", "g"), ("l", "m"), ("l", "b"), ("l", "s"), ("l", "t"), ("l", "p"), ("l", ""), ("", "m"), ("", "b"),
        ("p", "s"), ("", "s"), ("", "ss"), ("ng", ""), ("", "j"), ("", "ch"), ("", "k"), ("", "t"), ("", "p"), ("", ""),
    ]

    static func korean(_ word: String) -> String? {
        let scalars = Array(word.unicodeScalars)
        func syllable(_ i: Int) -> (initial: Int, medial: Int, final: Int)? {
            guard i < scalars.count, (0xAC00...0xD7A3).contains(scalars[i].value) else { return nil }
            let index = Int(scalars[i].value) - 0xAC00
            return (index / 588, (index % 588) / 28, index % 28)
        }
        guard scalars.indices.contains(where: { syllable($0) != nil }) else { return nil }
        var pieces: [String] = []
        var carry: String?
        var previousFinal = ""
        for i in scalars.indices {
            guard let s = syllable(i) else {
                if scalars[i].properties.isAlphabetic || scalars[i].properties.numericType != nil {
                    pieces.append(String(scalars[i]))
                }
                carry = nil; previousFinal = ""
                continue
            }
            var piece = carry ?? (s.initial == 5 && previousFinal == "l" ? "l" : initials[s.initial])
            piece += medials[s.medial]
            carry = nil
            previousFinal = ""
            if s.final != 0 {
                if let next = syllable(i + 1), next.initial == 11 {
                    piece += carried[s.final].stays
                    carry = carried[s.final].moves
                } else {
                    piece += finals[s.final]
                    previousFinal = finals[s.final]
                }
            }
            pieces.append(piece)
        }
        return pieces.joined(separator: " ")
    }

    // MARK: Hindi and Arabic

    static func hindi(_ word: String) -> String? {
        let core = word.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
        guard let last = core.unicodeScalars.last, (0x0900...0x097F).contains(last.value),
              var latin = core.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false)
        else { return nil }
        // Hindi drops the vowel written into a final consonant: तेरा is "tera", but बिन is "bin", not "bina".
        let isConsonant = (0x0915...0x0939).contains(last.value) || (0x0958...0x095F).contains(last.value)
        if isConsonant, latin.count > 2, latin.hasSuffix("a") { latin.removeLast() }
        return latin.lowercased().replacingOccurrences(of: "'", with: "")
    }

    /// Approximate: lyrics are usually written without short vowels, so mostly consonants come through.
    static func arabic(_ word: String) -> String? {
        guard word.unicodeScalars.contains(where: { (0x0600...0x06FF).contains($0.value) }) else { return nil }
        return word.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false)?
            .trimmingCharacters(in: .punctuationCharacters)
            .lowercased()
    }
}
