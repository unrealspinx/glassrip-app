import SwiftUI

/// Playback speed with the pitch following it, like a record played slower or faster.
struct PlaybackSpeedSheet: View {
    let player: Player
    @State private var height: CGFloat = 240

    private enum Preset: Double, CaseIterable, Identifiable {
        case slowed = 0.9, normal = 1.0, spedUp = 1.2
        var id: Double { rawValue }
        var name: String {
            switch self {
            case .slowed: "Slowed"
            case .normal: "Normal"
            case .spedUp: "Sped Up"
            }
        }
    }

    var body: some View {
        let speed = player.speed
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Playback Speed")
                    .font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Reset to Normal", systemImage: "arrow.counterclockwise") { player.setSpeed(1) }
                    .labelStyle(.iconOnly)
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    .disabled(speed == 1)
            }

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(Player.speedText(speed))
                    .font(.largeTitle.bold())
                    .monospacedDigit()
                    .contentTransition(.numericText(value: speed))
                    .animation(.snappy, value: speed)
                Text("×")
                    .font(.headline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(Player.speedText(speed)) times speed")

            Slider(value: Binding(get: { player.speed }, set: { player.setSpeed($0) }),
                   in: Player.speedRange) {  // setSpeed rounds; a step would draw 100 tick marks
                Text("Playback speed")
            } minimumValueLabel: {
                Text("0.5×").font(.caption).foregroundStyle(.secondary)
            } maximumValueLabel: {
                Text("1.5×").font(.caption).foregroundStyle(.secondary)
            }
            .accessibilityValue("\(Player.speedText(speed)) times")

            Picker("Preset", selection: Binding<Preset?>(
                get: { Preset(rawValue: speed) },
                set: { if let preset = $0 { player.setSpeed(preset.rawValue) } }
            )) {
                ForEach(Preset.allCases) { preset in
                    Text(preset.name).tag(Optional(preset))
                }
            }
            .pickerStyle(.segmented)
            .sensoryFeedback(.selection, trigger: Preset(rawValue: speed))

            Text("Pitch follows the speed. Stays set for every song.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .tint(.white)
        .padding(.horizontal, 20)
        .padding(.top, 6)
        .padding(.bottom, 14)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .presentationDetents([.height(height)])  // exactly as tall as the controls, at any text size
        .presentationDragIndicator(.hidden)
    }
}
