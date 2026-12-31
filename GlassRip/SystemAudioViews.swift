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
        view.tintColor = symbolHidden ? .clear : UIColor.white.withAlphaComponent(0.65)
        view.activeTintColor = symbolHidden ? .clear : .white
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
                        .foregroundStyle(.white)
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
                    .foregroundStyle(.white.opacity(0.65))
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
    @State private var system = SystemVolume()
    @State private var lastSet = Date.distantPast

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "speaker.fill")
                .accessibilityHidden(true)
            CapsuleBar(value: volume, label: "Volume", valueText: "\(Int(volume * 100)) percent") {
                volume = $0
                lastSet = .now
                system.set($0)
            }
            Image(systemName: "speaker.wave.3.fill")
                .accessibilityHidden(true)
        }
        .font(.system(size: 14))
        .foregroundStyle(.white.opacity(0.55))
        .background {
            SystemVolumeHost(system: system)
                .frame(width: 1, height: 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onReceive(AVAudioSession.sharedInstance().publisher(for: \.outputVolume).receive(on: DispatchQueue.main)) {
            // While dragging, iOS reports each step a moment late, which would pull the bar back.
            if Date.now.timeIntervalSince(lastSet) > 0.4 { volume = Double($0) }
        }
    }
}

/// iOS only lets an app change the volume through MPVolumeView's own slider.
@MainActor
final class SystemVolume {
    /// A one-point window onto an MPVolumeView placed outside it, so the system slider never shows.
    let container = UIView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
    private let view = MPVolumeView(frame: CGRect(x: -1000, y: 0, width: 200, height: 30))

    init() {
        container.clipsToBounds = true
        container.isUserInteractionEnabled = false
        container.addSubview(view)
    }

    func set(_ value: Double) {
        guard let slider = Self.slider(in: view) else { return }
        slider.setValue(Float(value), animated: false)
        slider.sendActions(for: .valueChanged)
    }

    /// The slider's depth inside MPVolumeView differs between iOS versions.
    private static func slider(in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let found = subview as? UISlider ?? slider(in: subview) { return found }
        }
        return nil
    }
}

private struct SystemVolumeHost: UIViewRepresentable {
    let system: SystemVolume
    func makeUIView(context: Context) -> UIView { system.container }
    func updateUIView(_ view: UIView, context: Context) {}
}
