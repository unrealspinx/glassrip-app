import AVFoundation
import AVKit
import MediaPlayer
import SwiftUI

/// The system AirPlay picker.
struct AirPlayButton: UIViewRepresentable {
    /// Another symbol is drawn over it: the button stays, without its own.
    var symbolHidden = false

    func makeUIView(context: Context) -> AVRoutePickerView {
        AVRoutePickerView()
    }

    func updateUIView(_ view: AVRoutePickerView, context: Context) {
        let ink: UIColor = context.environment.colorScheme == .light ? .black : .white
        view.tintColor = symbolHidden ? .clear : ink.withAlphaComponent(0.65)
        view.activeTintColor = symbolHidden ? .clear : ink
    }
}

/// Where the sound comes out now.
struct AudioDevice: Equatable {
    var name: String
    /// Nil for the iPhone itself, which keeps the AirPlay symbol.
    var symbol: String?

    static var current: AudioDevice {
        guard let port = AVAudioSession.sharedInstance().currentRoute.outputs.first else { return AudioDevice(name: "iPhone") }
        let name = port.portName.lowercased()
        let symbol: String
        switch port.portType {
        case .builtInSpeaker, .builtInReceiver: return AudioDevice(name: "iPhone")
        case .carAudio: symbol = "car.fill"
        case .airPlay: symbol = name.contains("homepod") ? "homepod.fill" : name.contains("tv") ? "appletv.fill" : "hifispeaker.fill"
        case .HDMI: symbol = "tv"
        case .headphones: symbol = "headphones"
        default:
            if name.contains("airpods max") { symbol = "airpodsmax" }
            else if name.contains("airpods pro") { symbol = "airpodspro" }
            else if name.contains("airpods") { symbol = "airpods" }
            else if name.contains("speaker") || name.contains("jbl") || name.contains("boom") { symbol = "hifispeaker.fill" }
            else if name.contains("car") { symbol = "car.fill" }
            else { symbol = "headphones" }
        }
        return AudioDevice(name: port.portName, symbol: UIImage(systemName: symbol) == nil ? "headphones" : symbol)
    }
}

/// The AirPlay button with the device playing now, like Apple Music's.
struct AudioDeviceButton: View {
    @State private var device = AudioDevice.current

    var body: some View {
        AirPlayButton(symbolHidden: device.symbol != nil)
            .frame(width: 34, height: 34)
            .scaleEffect(1.15)
            .overlay {
                if let symbol = device.symbol {
                    Image(systemName: symbol)
                        .font(.title3)
                        .foregroundStyle(.ink)
                        .allowsHitTesting(false)
                }
            }
            .frame(width: 44, height: 44)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Playing on \(device.name)")
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottom) {
                Text(device.name)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.ink.opacity(0.65))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .dynamicTypeSize(...DynamicTypeSize.large)
                    .offset(y: 11)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .receive(on: DispatchQueue.main)) { _ in device = .current }
    }
}

/// Shows and sets the iPhone's volume, and follows the hardware buttons.
struct VolumeBar: View {
    @State private var volume = Double(AVAudioSession.sharedInstance().outputVolume)
    @State private var system = SystemVolumeLink()
    @State private var lastSet = Date.distantPast
    @State private var held = false

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "speaker.fill")
                .accessibilityHidden(true)
            CapsuleBar(value: volume, label: "Volume", valueText: "\(Int(volume * 100)) percent", held: held) {
                volume = $0
                lastSet = .now
                system.view?.set($0)
            }
            // iOS's own volume slider lies over the bar, invisible, and takes the touches.
            .overlay {
                SystemVolumeHost(link: system) { value, holding in
                    volume = value
                    lastSet = .now
                    held = holding
                }
                .accessibilityHidden(true)
            }
            Image(systemName: "speaker.wave.3.fill")
                .accessibilityHidden(true)
        }
        .font(.system(size: 14))
        .foregroundStyle(.ink.opacity(0.55))
        .onReceive(AVAudioSession.sharedInstance().publisher(for: \.outputVolume).receive(on: DispatchQueue.main)) {
            // While dragging, iOS reports each step a moment late, which would pull the bar back.
            if !held, Date.now.timeIntervalSince(lastSet) > 0.4 { volume = Double($0) }
        }
    }
}

/// iOS only lets an app change the volume through MPVolumeView's own slider, and only while that view is really on
/// the screen. So it covers the bar, drawn with clear pictures. A finger on the slider's knob moves the slider
/// itself; one anywhere else on the bar moves it through `set`.
@MainActor
final class SystemVolume: UIView, UIGestureRecognizerDelegate {
    /// The volume while it is being dragged, and whether the finger is still down.
    var changed: ((Double, Bool) -> Void)?
    private let view = MPVolumeView()
    private weak var known: UISlider?
    private var start = 0.0
    private var checks = 0

    init() {
        super.init(frame: .zero)
        let clear = UIGraphicsImageRenderer(size: CGSize(width: 28, height: 28)).image { _ in }
        view.setVolumeThumbImage(clear, for: .normal)
        view.setMinimumVolumeSliderImage(clear, for: .normal)
        view.setMaximumVolumeSliderImage(clear, for: .normal)
        addSubview(view)
        let drag = UILongPressGestureRecognizer(target: self, action: #selector(dragged))
        drag.minimumPressDuration = 0
        drag.allowableMovement = .greatestFiniteMagnitude
        drag.delegate = self
        addGestureRecognizer(drag)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        view.frame = bounds
        view.layoutIfNeeded()
        _ = slider
    }

    private var slider: UISlider? {
        if let known, known.isDescendant(of: view) { return known }
        guard let found = Self.slider(in: view) else { return nil }
        found.addTarget(self, action: #selector(moved), for: .valueChanged)
        found.addTarget(self, action: #selector(released), for: [.touchUpInside, .touchUpOutside, .touchCancel])
        known = found
        return found
    }

    func set(_ value: Double) {
        guard let slider else {
            Diagnostics.log("volume: iOS gave no slider")
            changed?(Double(AVAudioSession.sharedInstance().outputVolume), false)  // never show a volume that isn't set
            return
        }
        slider.setValue(Float(value), animated: false)
        slider.sendActions(for: .valueChanged)
        checks += 1
        let check = checks
        Task {  // did iOS take it? The bar shows the truth if not
            try? await Task.sleep(for: .seconds(0.6))
            guard check == checks else { return }
            let now = Double(AVAudioSession.sharedInstance().outputVolume)
            Diagnostics.log(String(format: "volume: asked for %.2f, iOS is at %.2f", value, now))
            if abs(now - value) > 0.07 { changed?(now, false) }
        }
    }

    @objc private func moved(_ slider: UISlider) {
        if slider.isTracking { changed?(Double(slider.value), true) }
    }

    @objc private func released(_ slider: UISlider) {
        changed?(Double(slider.value), false)
        Diagnostics.log(String(format: "volume: slider let go at %.2f, iOS is at %.2f", slider.value, AVAudioSession.sharedInstance().outputVolume))
    }

    @objc private func dragged(_ gesture: UILongPressGestureRecognizer) {
        let x = Double(gesture.location(in: self).x), width = Double(max(bounds.width, 1))
        let at = Double(AVAudioSession.sharedInstance().outputVolume)
        switch gesture.state {
        case .began:
            start = at - x / width  // the bar moves with the finger from where it was
            changed?(at, true)
        case .changed:
            let value = min(max(start + x / width, 0), 1)
            changed?(value, true)
            set(value)
        default:
            let value = slider == nil ? at : min(max(start + x / width, 0), 1)
            changed?(value, false)
        }
    }

    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard let slider else { return true }
        let track = slider.trackRect(forBounds: slider.bounds)
        let knob = slider.thumbRect(forBounds: slider.bounds, trackRect: track, value: slider.value)
        return !knob.insetBy(dx: -8, dy: -16).contains(touch.location(in: slider))
    }

    /// Pulling the player down must not begin here.
    func gestureRecognizer(_ gesture: UIGestureRecognizer, shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool { true }

    /// The slider's depth inside MPVolumeView differs between iOS versions.
    private static func slider(in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let found = subview as? UISlider ?? slider(in: subview) { return found }
        }
        return nil
    }
}

@MainActor
private final class SystemVolumeLink {
    weak var view: SystemVolume?
}

private struct SystemVolumeHost: UIViewRepresentable {
    let link: SystemVolumeLink
    let changed: (Double, Bool) -> Void

    func makeUIView(context: Context) -> SystemVolume {
        let view = SystemVolume()
        link.view = view
        #if DEBUG
        let preview = UserDefaults.standard.double(forKey: "previewVolume")  // screenshot workflow
        if preview > 0 { Task { try? await Task.sleep(for: .seconds(3)); view.set(preview) } }
        #endif
        return view
    }

    func updateUIView(_ view: SystemVolume, context: Context) { view.changed = changed }
}
