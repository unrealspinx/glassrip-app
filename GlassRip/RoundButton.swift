import SwiftUI

extension Color {
    /// Behind a white symbol: it worked, or connect. A little deeper than the system's green, so white stands out on it.
    static let go = Color(red: 0.13, green: 0.62, blue: 0.27)
    /// Behind a white symbol: it failed, or delete.
    static let halt = Color(red: 0.87, green: 0.20, blue: 0.20)
    /// Behind Dolby's symbol: a soft black, light enough for the glass to show on a dark list.
    static let dolby = Color(white: 0.32)
}

/// A small round button with a white symbol on a colour, the size of the ones in a toolbar. `mark` is drawn when
/// there is no symbol, for a picture that isn't one of the system's.
struct RoundButton: View {
    let title: String
    let symbol: String?
    var mark: Image?
    let color: Color
    var isWorking = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                if isWorking {
                    ProgressView().controlSize(.small).tint(.white)
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                } else if let mark {
                    mark.foregroundStyle(.white)
                }
            }
            .frame(width: 34, height: 34)
            .glassEffect(.regular.tint(color).interactive(), in: .circle)
            .frame(width: 44, height: 44)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)  // in a list row, each button is then tapped on its own
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .accessibilityLabel(title)
    }
}
