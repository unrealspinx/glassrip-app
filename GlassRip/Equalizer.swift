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
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return nil }
        // Processing surround sound would lose Dolby Atmos, so it plays untouched
        let format = try? await track.load(.formatDescriptions).first
        let id = format.flatMap { CMAudioFormatDescriptionGetStreamBasicDescription($0)?.pointee.mFormatID }
        if id == kAudioFormatEnhancedAC3 || id == kAudioFormatAC3 { return nil }
        guard let tap = EqualizerTap.make() else { return nil }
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
                EqualizerGraph(gains: $equalizer.gains)
                    .opacity(equalizer.isOn ? 1 : 0.4)
                    .disabled(!equalizer.isOn)
                    .listRowInsets(EdgeInsets(top: 14, leading: 10, bottom: 12, trailing: 10))
            }
        }
        .navigationTitle("Equalizer")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The bands as points on a line, each dragged up or down, over a fading area, as in Spotify.
private struct EqualizerGraph: View {
    @Binding var gains: [Double]
    @State private var held: Int?
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .caption) private var labelHeight: CGFloat = 18

    private static let knob: CGFloat = 24

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { geometry in
                let points = places(in: geometry.size)
                ZStack {
                    ForEach(points.indices, id: \.self) { index in
                        Capsule().fill(.primary.opacity(0.12))
                            .frame(width: 3, height: geometry.size.height)
                            .position(x: points[index].x, y: geometry.size.height / 2)
                    }
                    EqualizerLine(gains: gains, limit: Equalizer.limit, inset: Self.knob / 2, closed: true)
                        .fill(LinearGradient(colors: [.accentColor.opacity(0.55), .accentColor.opacity(0.04)], startPoint: .top, endPoint: .bottom))
                    EqualizerLine(gains: gains, limit: Equalizer.limit, inset: Self.knob / 2, closed: false)
                        .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
                    ForEach(points.indices, id: \.self) { index in
                        knob(index).position(points[index])
                    }
                }
                .contentShape(Rectangle())
                .gesture(EqualizerTouch(isEnabled: isEnabled) { point in
                    let index = held ?? points.indices.min { abs(points[$0].x - point.x) < abs(points[$1].x - point.x) } ?? 0
                    held = index
                    let room = geometry.size.height - Self.knob
                    let share = 1 - Double((point.y - Self.knob / 2) / max(room, 1))
                    set(index, (share * 2 - 1) * Equalizer.limit)
                } ended: { held = nil })
            }
            .frame(height: 210)
            .animation(reduceMotion || held != nil ? nil : .smooth(duration: 0.3), value: gains)
            HStack(spacing: 0) {
                ForEach(Equalizer.bands.indices, id: \.self) { index in
                    Text(held == index ? Self.decibels(gains[index]) : Self.short(Equalizer.bands[index]))
                        .font(.caption.weight(held == index ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(held == index ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .frame(maxWidth: .infinity)
                }
            }
            .frame(height: labelHeight)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)  // six labels side by side have no room for more
            .accessibilityHidden(true)
        }
        .sensoryFeedback(.selection, trigger: held.map { gains[$0] == 0 } ?? false)
    }

    private func knob(_ index: Int) -> some View {
        Circle().fill(.white)
            .frame(width: Self.knob, height: Self.knob)
            .shadow(color: .black.opacity(0.3), radius: 3, y: 1)
            .scaleEffect(held == index ? 1.2 : 1)
            .accessibilityElement()
            .accessibilityLabel(Self.spoken(Equalizer.bands[index]))
            .accessibilityValue("\(gains[index].formatted()) decibels")
            .accessibilityAdjustableAction { set(index, gains[index] + ($0 == .increment ? 1 : -1)) }
    }

    /// The points stand over the middle of their labels.
    private func places(in size: CGSize) -> [CGPoint] {
        EqualizerLine(gains: gains, limit: Equalizer.limit, inset: Self.knob / 2, closed: false).points(in: CGRect(origin: .zero, size: size))
    }

    private func set(_ index: Int, _ gain: Double) {
        let rounded = min(max((gain * 2).rounded() / 2, -Equalizer.limit), Equalizer.limit)
        if gains[index] != rounded { gains[index] = rounded }
    }

    private static func decibels(_ gain: Double) -> String {
        gain.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false))) + " dB"
    }

    private static func short(_ frequency: Double) -> String {
        frequency >= 1000 ? "\((frequency / 1000).formatted())K" : "\(Int(frequency))"
    }

    private static func spoken(_ frequency: Double) -> String {
        frequency >= 1000 ? "\((frequency / 1000).formatted()) kilohertz" : "\(Int(frequency)) hertz"
    }
}

/// A straight line through the bands' gains, or the area under it.
private struct EqualizerLine: Shape {
    var gains: [Double]
    let limit: Double
    let inset: CGFloat
    let closed: Bool

    var animatableData: EqualizerGains {
        get { EqualizerGains(values: gains) }
        set { gains = newValue.values }
    }

    func points(in rect: CGRect) -> [CGPoint] {
        let step = rect.width / CGFloat(max(gains.count, 1)), room = max(rect.height - inset * 2, 1)
        return gains.enumerated().map { index, gain in
            let share = CGFloat((gain + limit) / (2 * limit))
            return CGPoint(x: rect.minX + step * (CGFloat(index) + 0.5), y: rect.maxY - inset - room * share)
        }
    }

    func path(in rect: CGRect) -> Path {
        let points = points(in: rect)
        guard let first = points.first, let last = points.last else { return Path() }
        var path = Path()
        path.addLines(points)
        if closed {
            path.addLine(to: CGPoint(x: last.x, y: rect.maxY))
            path.addLine(to: CGPoint(x: first.x, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

private struct EqualizerGains: VectorArithmetic {
    var values: [Double]
    static var zero: EqualizerGains { EqualizerGains(values: []) }
    private static func each(_ a: EqualizerGains, _ b: EqualizerGains, _ join: (Double, Double) -> Double) -> EqualizerGains {
        let count = max(a.values.count, b.values.count)
        return EqualizerGains(values: (0..<count).map {
            join($0 < a.values.count ? a.values[$0] : 0, $0 < b.values.count ? b.values[$0] : 0)
        })
    }
    static func + (a: EqualizerGains, b: EqualizerGains) -> EqualizerGains { each(a, b, +) }
    static func - (a: EqualizerGains, b: EqualizerGains) -> EqualizerGains { each(a, b, -) }
    mutating func scale(by factor: Double) { values = values.map { $0 * factor } }
    var magnitudeSquared: Double { values.reduce(0) { $0 + $1 * $1 } }
}

/// A finger on the graph moves a band at once. Scrolling the list and pulling the sheet down wait for it.
private struct EqualizerTouch: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let moved: (CGPoint) -> Void
    let ended: () -> Void

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { true }
    }

    init(isEnabled: Bool, moved: @escaping (CGPoint) -> Void, ended: @escaping () -> Void) {
        self.isEnabled = isEnabled
        self.moved = moved
        self.ended = ended
    }

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let gesture = UILongPressGestureRecognizer()
        gesture.minimumPressDuration = 0
        gesture.allowableMovement = .greatestFiniteMagnitude
        gesture.delegate = context.coordinator
        gesture.isEnabled = isEnabled
        return gesture
    }

    func updateUIGestureRecognizer(_ gesture: UILongPressGestureRecognizer, context: Context) {
        gesture.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ gesture: UILongPressGestureRecognizer, context: Context) {
        switch gesture.state {
        case .began, .changed: moved(context.converter.location(in: .local))
        default: ended()
        }
    }
}
