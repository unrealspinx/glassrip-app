import AVFoundation
import Foundation

/// What a song's audio really is. Normally read by the computer from the file's own headers when it prepared the
/// copy (server/quality.py: mutagen, or FFprobe for files mutagen doesn't know), so the label reads the same in the
/// app, the tray and the log. For a song saved before the computer measured it, the iPhone reads the same from the
/// audio track itself (`of(_:)`). Nothing here guesses: a field that couldn't be measured is nil.
///
/// The rule, the same as the computer's: ALAC or FLAC is Lossless, and Hi-Res Lossless when it has more than 16
/// bits or more than 48 kHz.
struct AudioQuality: Codable, Hashable {
    enum Classification: String, Codable { case lossless, hires, compressed, unknown }

    var classification: Classification?
    var lossless: Bool?
    /// The codec of the file the iPhone receives, e.g. "alac".
    var codec: String?
    var container: String?
    /// What that file was made from, e.g. "flac" for an ALAC copy of a FLAC file.
    var sourceCodec: String?
    var bitDepth: Int?
    var sourceBitDepth: Int?
    var sampleRate: Int?
    var sourceSampleRate: Int?
    var channels: Int?
    /// Bits per second, when the file states it.
    var bitrate: Int?
    var evidence: String?
    /// "Lossless" or "Hi-Res Lossless"; nil for other audio.
    var badge: String?
    /// "24-bit/96 kHz", "44.1 kHz", "ALAC", or the codec of compressed audio.
    var detail: String?
    /// "Hi-Res Lossless · 24-bit/96 kHz", "Lossless · 44.1 kHz", "AAC". Nil when unknown.
    var label: String?
    /// "Hi-Res Lossless, 24-bit, 96 kilohertz", for VoiceOver.
    var spokenLabel: String?
    /// Dolby Atmos, which only the computer can tell from ordinary surround. Not lossless.
    var atmos: Bool?
    /// Where the computer got a lossless or Dolby Atmos copy, by the name the user gave it, and how many seconds that took.
    var origin: String?
    var originSeconds: Double?

    /// The Dolby Atmos switch in Audio Quality, on unless turned off.
    static let atmosKey = "dolbyAtmos"
    static var wantsAtmos: Bool { UserDefaults.standard.object(forKey: atmosKey) as? Bool ?? true }

    /// The badge to show: only for audio measured as lossless.
    var losslessBadge: String? {
        switch classification {
        case .hires?: "Hi-Res Lossless"
        case .lossless?: "Lossless"
        default: nil
        }
    }

    /// "ALAC, made from FLAC · Stereo · 1204 kbps": the technical details under the label.
    var technicalLine: String? {
        var parts: [String] = []
        if let codec = Self.name(codec) {
            if let source = Self.name(sourceCodec), source != codec {
                parts.append("\(codec), made from \(source)")
            } else if losslessBadge != nil {
                parts.append(codec)
            }
        }
        switch channels {
        case 1?: parts.append("Mono")
        case 2?: parts.append("Stereo")
        case let count?: parts.append("\(count) channels")
        case nil: break
        }
        if let bitrate, bitrate >= 1000 {
            parts.append(Self.kbps(bitrate))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "77 kbps".
    static func kbps(_ bitrate: Int) -> String { "\(bitrate / 1000) kbps" }

    /// The codec and average bitrate as the iPhone reads them, for songs saved without them.
    static func read(_ asset: AVAsset) async -> (codec: String?, bitrate: Int?) {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return (nil, nil) }
        let rate = (try? await track.load(.estimatedDataRate)) ?? 0
        let format = try? await track.load(.formatDescriptions).first
        let id = format.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mFormatID }
        let codec: String?
        switch id {
        case kAudioFormatOpus: codec = "opus"
        case kAudioFormatMPEG4AAC: codec = "aac"
        case kAudioFormatMPEGLayer3: codec = "mp3"
        default: codec = nil
        }
        return (codec, rate >= 1000 ? Int(rate) : nil)
    }

    /// The computer's rule, for audio the iPhone measures itself.
    static func classify(lossless: Bool, bitDepth: Int?, sampleRate: Int?) -> Classification {
        guard lossless else { return .compressed }
        return (bitDepth ?? 0) > 16 || (sampleRate ?? 0) > 48_000 ? .hires : .lossless
    }

    /// "44.1", "48", "96", "192", "22.05": as the computer writes it.
    static func kilohertz(_ rate: Int) -> String {
        String(format: "%g", (Double(rate) / 10).rounded() / 100)
    }

    /// The quality of the asset's first audio track, read by the iPhone. Nil when it isn't ALAC or FLAC, or can't
    /// be read.
    @available(iOS 16, macOS 13, *)  // the app needs iOS 26; this keeps the Mac test build happy
    static func of(_ asset: AVAsset) async -> AudioQuality? {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let format = try? await track.load(.formatDescriptions).first,
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee else { return nil }
        return from(formatID: description.mFormatID, flags: description.mFormatFlags,
                    bitsPerChannel: description.mBitsPerChannel, sampleRate: description.mSampleRate,
                    channels: description.mChannelsPerFrame)
    }

    static func from(formatID: AudioFormatID, flags: AudioFormatFlags, bitsPerChannel: UInt32,
                     sampleRate: Double, channels: UInt32 = 0) -> AudioQuality? {
        let codec: String
        switch formatID {
        case kAudioFormatAppleLossless: codec = "alac"
        case kAudioFormatFLAC: codec = "flac"
        default: return nil
        }
        guard sampleRate > 0 else { return nil }
        // ALAC and FLAC give the source's bit depth in the flags (kAppleLosslessFormatFlag_16BitSourceData = 1 ...).
        let fromFlags: Int? = switch flags {
        case 1: 16
        case 2: 20
        case 3: 24
        case 4: 32
        default: nil
        }
        var q = AudioQuality()
        q.codec = codec
        q.lossless = true
        q.bitDepth = fromFlags ?? (bitsPerChannel > 0 ? Int(bitsPerChannel) : nil)
        q.sampleRate = Int(sampleRate.rounded())
        q.channels = channels > 0 ? Int(channels) : nil
        q.evidence = "device"
        let classification = classify(lossless: true, bitDepth: q.bitDepth, sampleRate: q.sampleRate)
        q.classification = classification
        let badge = classification == .hires ? "Hi-Res Lossless" : "Lossless"
        let khz = kilohertz(q.sampleRate ?? 0)
        q.badge = badge
        q.detail = q.bitDepth.map { "\($0)-bit/\(khz) kHz" } ?? "\(khz) kHz"
        q.label = "\(badge) · \(q.detail ?? "")"
        var spoken: [String] = [badge]
        if let depth = q.bitDepth { spoken.append("\(depth)-bit") }
        spoken.append("\(khz) kilohertz")
        q.spokenLabel = spoken.joined(separator: ", ")
        return q
    }

    static func name(_ codec: String?) -> String? {
        guard let codec, !codec.isEmpty else { return nil }
        return ["flac": "FLAC", "alac": "ALAC", "aac": "AAC", "opus": "Opus", "mp3": "MP3", "vorbis": "Vorbis", "eac3": "Dolby Digital Plus"][codec] ?? codec.uppercased()
    }
}

extension AudioQuality {
    /// Never fails: a field with an unexpected type is dropped, and a value that isn't an object at all gives an
    /// empty record, so an odd answer from the computer can't stop a song from playing.
    init(from decoder: Decoder) throws {
        self.init()
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        classification = (try? c.decodeIfPresent(String.self, forKey: .classification)).flatMap { Classification(rawValue: $0) }
        lossless = try? c.decodeIfPresent(Bool.self, forKey: .lossless)
        codec = try? c.decodeIfPresent(String.self, forKey: .codec)
        container = try? c.decodeIfPresent(String.self, forKey: .container)
        sourceCodec = try? c.decodeIfPresent(String.self, forKey: .sourceCodec)
        bitDepth = try? c.decodeIfPresent(Int.self, forKey: .bitDepth)
        sourceBitDepth = try? c.decodeIfPresent(Int.self, forKey: .sourceBitDepth)
        sampleRate = try? c.decodeIfPresent(Int.self, forKey: .sampleRate)
        sourceSampleRate = try? c.decodeIfPresent(Int.self, forKey: .sourceSampleRate)
        channels = try? c.decodeIfPresent(Int.self, forKey: .channels)
        bitrate = try? c.decodeIfPresent(Int.self, forKey: .bitrate)
        evidence = try? c.decodeIfPresent(String.self, forKey: .evidence)
        badge = try? c.decodeIfPresent(String.self, forKey: .badge)
        detail = try? c.decodeIfPresent(String.self, forKey: .detail)
        label = try? c.decodeIfPresent(String.self, forKey: .label)
        spokenLabel = try? c.decodeIfPresent(String.self, forKey: .spokenLabel)
        atmos = try? c.decodeIfPresent(Bool.self, forKey: .atmos)
        origin = try? c.decodeIfPresent(String.self, forKey: .origin)
        originSeconds = try? c.decodeIfPresent(Double.self, forKey: .originSeconds)
    }
}
