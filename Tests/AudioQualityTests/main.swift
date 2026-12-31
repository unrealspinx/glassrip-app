// Compiled together with GlassRip/AudioQuality.swift by the build workflow:
//   xcrun swiftc GlassRip/AudioQuality.swift Tests/AudioQualityTests/main.swift -o quality-tests && ./quality-tests Tests/AudioQualityTests/cases.json
// cases.json holds audioQuality objects made by server/quality.py; server/tests/test_quality.py checks they still match.
import AVFoundation
import Foundation

var failures = 0
func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message)")
    }
}

let path = CommandLine.arguments.dropFirst().first ?? "Tests/AudioQualityTests/cases.json"
let cases = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[String: Any]] ?? []
check(cases.count >= 8, "cases loaded from \(path)")
for item in cases {
    let expected: [String: Any] = item["record"] as? [String: Any] ?? [:]
    let record = try JSONSerialization.data(withJSONObject: expected)
    let quality = try JSONDecoder().decode(AudioQuality.self, from: record)
    check(quality.label == expected["label"] as? String, "label \(quality.label ?? "nil")")
    check(quality.spokenLabel == expected["spokenLabel"] as? String, "spoken \(quality.spokenLabel ?? "nil")")
    check(quality.classification?.rawValue == expected["classification"] as? String, "classification")
    check(quality.losslessBadge == item["losslessBadge"] as? String, "badge \(quality.losslessBadge ?? "nil") for \(quality.label ?? "nil")")
    check(quality.technicalLine == item["technicalLine"] as? String, "technical \(quality.technicalLine ?? "nil")")
    check(quality.badge == quality.losslessBadge, "the server's badge and the app's agree for \(quality.label ?? "nil")")
    let again = try JSONDecoder().decode(AudioQuality.self, from: JSONEncoder().encode(quality))
    check(again == quality, "saved and read back unchanged")
}

// What the iPhone reads from a saved song's audio gives the same labels as the computer, by the same rule.
let flagsForDepth: [Int: AudioFormatFlags] = [16: 1, 20: 2, 24: 3, 32: 4]
for item in cases {
    let r = item["record"] as? [String: Any] ?? [:]
    guard ["lossless", "hires"].contains(r["classification"] as? String ?? ""), let rate = r["sampleRate"] as? Int,
          let codec = r["codec"] as? String else { continue }
    let depth = r["bitDepth"] as? Int
    let device = AudioQuality.from(formatID: codec == "flac" ? kAudioFormatFLAC : kAudioFormatAppleLossless,
                                   flags: depth.flatMap { flagsForDepth[$0] } ?? 0, bitsPerChannel: 0,
                                   sampleRate: Double(rate), channels: 2)
    check(device?.label == r["label"] as? String, "device label \(device?.label ?? "nil") for \(r["label"] ?? "")")
    check(device?.spokenLabel == r["spokenLabel"] as? String, "device spoken \(device?.spokenLabel ?? "nil")")
}
let hiRes48 = AudioQuality.from(formatID: kAudioFormatAppleLossless, flags: 3, bitsPerChannel: 0, sampleRate: 48_000)
check(hiRes48?.losslessBadge == "Hi-Res Lossless" && hiRes48?.label == "Hi-Res Lossless · 24-bit/48 kHz", "24-bit/48 kHz is Hi-Res")
let cd = AudioQuality.from(formatID: kAudioFormatFLAC, flags: 1, bitsPerChannel: 0, sampleRate: 44_100)
check(cd?.losslessBadge == "Lossless", "16-bit/44.1 kHz is Lossless")
check(AudioQuality.from(formatID: kAudioFormatAppleLossless, flags: 1, bitsPerChannel: 0, sampleRate: 96_000)?.losslessBadge
      == "Hi-Res Lossless", "16-bit/96 kHz is Hi-Res")
check(AudioQuality.from(formatID: kAudioFormatMPEG4AAC, flags: 0, bitsPerChannel: 0, sampleRate: 44_100) == nil, "AAC gets no quality")
check(AudioQuality.kilohertz(22_050) == "22.05" && AudioQuality.kilohertz(192_000) == "192", "kilohertz like the computer")

// An odd answer from the computer never stops a song: wrong types are dropped, a non-object gives an empty record.
struct Status: Decodable { var key: String; var audioQuality: AudioQuality? }
let odd = #"{"key": "yt-x", "audioQuality": {"classification": "fancy", "bitDepth": "24", "sampleRate": 96000.5, "codec": 7, "label": "Lossless"}}"#
if let status = try? JSONDecoder().decode(Status.self, from: Data(odd.utf8)) {
    check(status.audioQuality?.classification == nil && status.audioQuality?.bitDepth == nil, "odd fields dropped")
    check(status.audioQuality?.losslessBadge == nil, "no badge without a known classification")
    check(status.audioQuality?.label == "Lossless", "good fields kept")
} else {
    check(false, "a status with odd quality fields still decodes")
}
for value in ["\"lossless\"", "42", "[1, 2]", "true"] {
    let text = #"{"key": "yt-x", "audioQuality": "# + value + "}"
    let status = try? JSONDecoder().decode(Status.self, from: Data(text.utf8))
    check(status?.key == "yt-x" && status?.audioQuality?.label == nil, "audioQuality \(value) is ignored")
}
let none = try? JSONDecoder().decode(Status.self, from: Data(#"{"key": "yt-x", "audioQuality": null}"#.utf8))
check(none?.key == "yt-x" && none?.audioQuality == nil, "null is no quality")

// Where the copy came from, also after it is saved with the song.
let fetched = try JSONDecoder().decode(AudioQuality.self, from: Data(#"{"codec": "alac", "origin": "My Source", "originSeconds": 3}"#.utf8))
let kept = try JSONDecoder().decode(AudioQuality.self, from: JSONEncoder().encode(fetched))
check(kept.origin == "My Source" && kept.originSeconds == 3, "source and time are read and kept")

if failures > 0 {
    print("\(failures) audio quality check(s) failed")
    exit(1)
}
print("audio quality: all checks passed")
