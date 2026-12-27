import AVFoundation
import SwiftUI

/// A picture for `MeltingArt`, with how light its lower part is, measured once.
struct MeltingStill: Equatable {
    let image: UIImage
    /// 0 (black) to 1 (white).
    let light: Double

    init(_ image: UIImage) {
        self.image = image
        light = Self.lowerLight(of: image)
    }

    /// The first frame of an animated cover: what the page continues below the video.
    static func frame(of video: URL) async -> MeltingStill? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 600, height: 800)
        guard let frame = try? await generator.image(at: .zero) else { return nil }
        return MeltingStill(UIImage(cgImage: frame.image))
    }

    private static func lowerLight(of image: UIImage) -> Double {
        let side = 8
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let source = image.cgImage else { return 1 }
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return 1 }
        var total = 0.0
        let first = side * (side - 3)  // the last three rows
        for index in first..<(side * side) {
            let start = index * 4
            total += 0.2126 * Double(pixels[start]) + 0.7152 * Double(pixels[start + 1]) + 0.0722 * Double(pixels[start + 2])
        }
        return total / Double(side * 3) / 255
    }
}

/// A cover from edge to edge whose lower part melts into its own blurred reflection, so the art seems to go on
/// down the screen. It never becomes a flat colour made from the cover: the reflection only darkens, enough for
/// white text on it.
struct MeltingArt<Top: View>: View {
    let still: MeltingStill?
    /// Height over width: 1 for a cover, 4/3 for an animated one.
    let ratio: CGFloat
    /// How dark the far end is, 1 being black.
    let endDarkness: Double
    /// How far down the art goes on, in heights of the cover. Nil fills the whole view.
    var reach: CGFloat?
    @ViewBuilder let top: () -> Top

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let cover = width * ratio
            let height = reach.map { min(geometry.size.height, cover * $0) } ?? geometry.size.height
            ZStack(alignment: .top) {
                if let still {
                    VStack(spacing: 0) {
                        Image(uiImage: still.image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: width, height: cover)
                            .clipped()
                        // The reflection meets the cover's own bottom edge, so there is no seam.
                        Image(uiImage: still.image)
                            .resizable()
                            .frame(width: width, height: max(height - cover, 1))
                            .scaleEffect(y: -1)
                    }
                    .blur(radius: 40, opaque: true)
                    .scaleEffect(x: 1.25)  // the blur's darker sides stay off the screen
                }
                top()
                    .frame(width: width, height: cover)
                    .clipped()
                    .mask {
                        LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.6),
                                               .init(color: .black.opacity(0.5), location: 0.82), .init(color: .clear, location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                shade(cover: cover, height: height)
            }
            .frame(width: width, height: height, alignment: .top)
            .clipped()
        }
        .accessibilityHidden(true)
    }

    private func shade(cover: CGFloat, height: CGFloat) -> some View {
        // White text keeps well above 4.5:1 also on a white cover, and an orange edge (Graduation) doesn't turn tan.
        let base = max(0.58, 1 - 0.28 / max(still?.light ?? 0, 0.01))
        let end = cover / max(height, cover, 1)
        return LinearGradient(stops: [.init(color: .clear, location: 0),
                                      .init(color: .clear, location: end * 0.45),
                                      .init(color: .black.opacity(base * 0.8), location: end * 0.8),
                                      .init(color: .black.opacity(base), location: end),
                                      .init(color: .black.opacity(max(base, endDarkness)), location: 1)],
                              startPoint: .top, endPoint: .bottom)
    }
}
