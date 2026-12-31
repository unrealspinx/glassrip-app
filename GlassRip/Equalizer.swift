import AVFoundation
import MediaToolbox
import Observation
import SwiftUI

/// Six bands of equalizer over everything the app plays. The settings are kept between launches.
@MainActor
@Observable
final class Equalizer {
    static let shared = Equalizer()
    nonisolated static let bands: [Double] = [60, 150, 400, 1000, 2400, 15000]
    nonisolated static let limit = 12.0

    enum Preset: String, CaseIterable, Identifiable {
        case flat = "Flat", bassBoost = "Bass Boost", bassReducer = "Bass Reducer", electronic = "Electronic"
        case hipHop = "Hip-Hop", loudness = "Loudness", rock = "Rock", treble = "Treble Boost", vocal = "Vocal Boost"
        var id: String { rawValue }
        var gains: [Double] {
            switch self {
            case .flat: [0, 0, 0, 0, 0, 0]
            case .bassBoost: [6, 4.5, 1.5, 0, 0, 0]
            case .bassReducer: [-6, -4.5, -1.5, 0, 0, 0]
            case .electronic: [5, 3, 0, -1, 2, 5]
            case .hipHop: [5, 3.5, 0, -1, 1, 3]
            case .loudness: [6, 3, 0, 0, 1, 5]
            case .rock: [5, 3, -1, 0, 2.5, 4.5]
            case .treble: [0, 0, 0, 1.5, 4, 6]
            case .vocal: [-3, -1.5, 2.5, 4, 3, 0]
            }
        }
    }

    var isOn: Bool { didSet { save() } }
    var gains: [Double] { didSet { save() } }
    /// Called when the sound has to be processed from now on, or no longer.
    @ObservationIgnored var changed: (() -> Void)?

    var isActive: Bool { isOn && gains.contains { abs($0) > 0.05 } }
    var preset: Preset? { Preset.allCases.first { $0.gains == gains } }

    private init() {
        isOn = UserDefaults.standard.bool(forKey: "equalizerOn")
        let saved = UserDefaults.standard.array(forKey: "equalizerGains") as? [Double] ?? []
        gains = saved.count == Self.bands.count ? saved : Preset.flat.gains
        publish()
    }

    private func save() {
        UserDefaults.standard.set(isOn, forKey: "equalizerOn")
        UserDefaults.standard.set(gains, forKey: "equalizerGains")
        publish()
        changed?()
    }

    private func publish() {
        for (index, gain) in gains.enumerated() { EqualizerTap.wanted[index] = isOn ? Float(gain) : 0 }
    }

    /// The processing for one song. Nil when its audio track can't be read.
    nonisolated static func mix(for asset: AVAsset) async -> AVAudioMix? {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first, let tap = EqualizerTap.make() else { return nil }
        let parameters = AVMutableAudioMixInputParameters(track: track)
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }
}

/// The filters for one song. They run on the audio thread, so nothing here allocates or waits while playing.
private final class EqualizerTap {
    static let count = Equalizer.bands.count
    /// The gains to use, in decibels: written by the settings, read by the audio thread.
    nonisolated(unsafe) static let wanted: UnsafeMutablePointer<Float> = {
        let values = UnsafeMutablePointer<Float>.allocate(capacity: count)
        values.initialize(repeating: 0, count: count)
        return values
    }()

    private static let channels = 8
    private let applied = UnsafeMutablePointer<Float>.allocate(capacity: count)
    private let factors = UnsafeMutablePointer<Double>.allocate(capacity: count * 5)
    private let memory = UnsafeMutablePointer<Double>.allocate(capacity: count * 2 * channels)
    private var level = 1.0
    private var rate = 44100.0
    private var usable = false

    init() {
        applied.initialize(repeating: .nan, count: Self.count)
        factors.initialize(repeating: 0, count: Self.count * 5)
        memory.initialize(repeating: 0, count: Self.count * 2 * Self.channels)
    }

    deinit {
        applied.deallocate()
        factors.deallocate()
        memory.deallocate()
    }

    static func make() -> MTAudioProcessingTap? {
        let filters = Unmanaged.passRetained(EqualizerTap())
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: filters.toOpaque(),
            init: { _, info, storage in storage.pointee = info },
            finalize: { tap in Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release() },
            prepare: { tap, _, format in
                Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue().prepare(format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, framesOut, flagsOut in
                guard MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flagsOut, nil, framesOut) == noErr else { return }
                Unmanaged<EqualizerTap>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                    .process(buffers, frames: Int(framesOut.pointee))
            })
        let tap = created { MTAudioProcessingTapCreate(kCFAllocatorDefault, &callbacks, kMTAudioProcessingTapCreationFlag_PostEffects, $0) }
        if tap == nil { filters.release() }
        return plain(tap)
    }

    // SDKs differ in whether the new tap comes managed; these accept both.
    private static func created<T>(_ create: (UnsafeMutablePointer<T?>) -> OSStatus) -> T? {
        var made: T?
        return create(&made) == noErr ? made : nil
    }
    private static func plain(_ tap: MTAudioProcessingTap?) -> MTAudioProcessingTap? { tap }
    private static func plain(_ tap: Unmanaged<MTAudioProcessingTap>?) -> MTAudioProcessingTap? { tap?.takeRetainedValue() }

    private func prepare(_ format: AudioStreamBasicDescription) {
        rate = format.mSampleRate
        usable = format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0
            && format.mBitsPerChannel == 32 && rate > 0
        memory.update(repeating: 0, count: Self.count * 2 * Self.channels)
        applied.update(repeating: .nan, count: Self.count)
    }

    private func process(_ buffers: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        guard usable, frames > 0 else { return }
        var highest = 0.0
        for band in 0..<Self.count {
            let gain = Self.wanted[band]
            highest = max(highest, Double(gain))
            if gain != applied[band] {
                applied[band] = gain
                design(band, gain: Double(gain))
            }
        }
        // Boosted bands would distort at full volume, so everything is lowered by the largest boost.
        let target = pow(10, -highest / 20)
        let step = (target - level) / Double(frames)
        var channel = 0
        for buffer in UnsafeMutableAudioBufferListPointer(buffers) {
            let stride = max(1, Int(buffer.mNumberChannels))
            guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let length = min(frames, Int(buffer.mDataByteSize) / (4 * stride))
            for part in 0..<stride where channel < Self.channels {
                run(samples + part, stride: stride, frames: length, memory: memory + channel * Self.count * 2, step: step)
                channel += 1
            }
        }
        level = target
    }

    private func run(_ samples: UnsafeMutablePointer<Float>, stride: Int, frames: Int, memory: UnsafeMutablePointer<Double>, step: Double) {
        var volume = level
        for frame in 0..<frames {
            volume += step
            var value = Double(samples[frame * stride]) * volume
            for band in 0..<Self.count where applied[band] != 0 {
                let f = factors + band * 5, z = memory + band * 2
                let out = f[0] * value + z[0]
                z[0] = f[1] * value - f[3] * out + z[1]
                z[1] = f[2] * value - f[4] * out
                value = out
            }
            samples[frame * stride] = Float(value)
        }
    }

    /// Robert Bristow-Johnson's filters: shelves at both ends, peaks between them.
    private func design(_ band: Int, gain: Double) {
        let a = pow(10, gain / 40)
        let w = 2 * Double.pi * min(Equalizer.bands[band], rate * 0.45) / rate
        let cosine = cos(w), sine = sin(w)
        var b0, b1, b2, a0, a1, a2: Double
        if band == 0 || band == Self.count - 1 {
            let side = band == 0 ? 1.0 : -1.0
            let slope = 2 * a.squareRoot() * sine / 2 * 2.0.squareRoot()
            b0 = a * ((a + 1) - side * (a - 1) * cosine + slope)
            b1 = side * 2 * a * ((a - 1) - side * (a + 1) * cosine)
            b2 = a * ((a + 1) - side * (a - 1) * cosine - slope)
            a0 = (a + 1) + side * (a - 1) * cosine + slope
            a1 = -side * 2 * ((a - 1) + side * (a + 1) * cosine)
            a2 = (a + 1) + side * (a - 1) * cosine - slope
        } else {
            let alpha = sine / 2  // Q of 1
            (b0, b1, b2) = (1 + alpha * a, -2 * cosine, 1 - alpha * a)
            (a0, a1, a2) = (1 + alpha / a, -2 * cosine, 1 - alpha / a)
        }
        let f = factors + band * 5
        (f[0], f[1], f[2], f[3], f[4]) = (b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0)
    }
}

struct EqualizerView: View {
    @Bindable private var equalizer = Equalizer.shared

    var body: some View {
        Form {
            Section {
                Toggle("Equalizer", isOn: $equalizer.isOn)
                Picker("Preset", selection: Binding(get: { equalizer.preset }, set: { if let new = $0 { equalizer.gains = new.gains } })) {
                    if equalizer.preset == nil { Text("Custom").tag(Equalizer.Preset?.none) }
                    ForEach(Equalizer.Preset.allCases) { Text($0.rawValue).tag(Optional($0)) }
                }
                .disabled(!equalizer.isOn)
            } footer: {
                Text("Applies to every song. Boosting lowers the overall volume a little, so the sound doesn't distort.")
            }
            Section {
                ForEach(Equalizer.bands.indices, id: \.self) { index in
                    let name = Self.name(Equalizer.bands[index])
                    let gain = equalizer.gains[index]
                    HStack(spacing: 12) {
                        Text(name).frame(width: 62, alignment: .leading)
                        Slider(value: Binding(get: { equalizer.gains[index] }, set: { equalizer.gains[index] = ($0 * 2).rounded() / 2 }),
                               in: -Equalizer.limit...Equalizer.limit) { Text(name) }
                            .accessibilityValue("\(gain.formatted()) decibels")
                        Text(gain.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false))))
                            .frame(width: 46, alignment: .trailing)
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline.monospacedDigit())
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
                }
            } header: {
                Text("Bands (dB)")
            }
            .disabled(!equalizer.isOn)
        }
        .navigationTitle("Equalizer")
        .navigationBarTitleDisplayMode(.inline)
    }

    private static func name(_ frequency: Double) -> String {
        frequency >= 1000 ? "\((frequency / 1000).formatted()) kHz" : "\(Int(frequency)) Hz"
    }
}
