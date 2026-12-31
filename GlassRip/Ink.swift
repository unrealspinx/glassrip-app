import SwiftUI

/// The player's and the album page's text: white over a dark cover, black over a white one. Both views set the
/// color scheme from the cover, and these follow it.
extension ShapeStyle where Self == Color {
    static var ink: Color { Inks.ink }
    /// What `ink` is written on.
    static var paper: Color { Inks.paper }
}

private enum Inks {
    static let ink = Color(uiColor: UIColor { $0.userInterfaceStyle == .light ? .black : .white })
    static let paper = Color(uiColor: UIColor { $0.userInterfaceStyle == .light ? .white : .black })
}
