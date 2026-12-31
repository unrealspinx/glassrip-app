import AVFoundation

/// Whether this iPhone can play Opus audio in an MP4 file, checked once by decoding a tiny bundled
/// sample (OpusProbe.m4a, 0.3 s). Opus files are about 40% smaller than AAC at the same quality; the app
/// asks the computer for them only when this says yes, and gets AAC otherwise.
enum OpusSupport {
    private static let check = Task.detached(priority: .userInitiated) { () -> Bool in
        guard let url = Bundle.main.url(forResource: "OpusProbe", withExtension: "m4a") else { return false }
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true,
              let track = try? await asset.loadTracks(withMediaType: .audio).first,
              let reader = try? AVAssetReader(asset: asset) else { return false }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        defer { reader.cancelReading() }
        return output.copyNextSampleBuffer() != nil
    }

    /// Starts the check now, so the first song after launch doesn't wait for it.
    static func warmUp() { _ = check }

    static var playable: Bool {
        get async { await check.value }
    }
}

/// The format and rate songs come in, chosen in Settings. The raw value is what /resolve calls "audio".
enum StreamFormat: String, CaseIterable, Identifiable {
    case opus, opusHigh = "opus-high", aac

    static let storageKey = "streamFormat"
    static var chosen: StreamFormat {
        StreamFormat(rawValue: UserDefaults.standard.string(forKey: storageKey) ?? "") ?? .opus
    }

    var id: String { rawValue }
    var title: String {
        switch self {
        case .opus: "Opus · 70 kbps"
        case .opusHigh: "Opus · 130 kbps"
        case .aac: "AAC · 128 kbps"
        }
    }
}
