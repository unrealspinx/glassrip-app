import AVFoundation
import SwiftUI

/// The colours along the bottom edge of a cover, flowing on below it: sharp at the cover, softer further down.
enum ArtFlow {
    static let columns = 48
    private static let rows = 32
    /// Row by row, how far the colours have run into each other.
    private static let kernels: [[Float]] = (0..<rows).map { row in
        let spread = 0.6 + 16 * pow(Double(row) / Double(rows - 1), 0.55)
        return (0...Int(3 * spread)).map { Float(exp(-Double($0 * $0) / (2 * spread * spread))) }
    }

    /// The bottom edge of a picture, just above the last rows, which can hold a border.
    static func edge(of image: CGImage) -> [SIMD3<Float>]? {
        let height = CGFloat(image.height)
        let strip = CGRect(x: 0, y: (height * 0.97).rounded(.down), width: CGFloat(image.width), height: max(1, (height * 0.025).rounded()))
        guard let source = image.cropping(to: strip) else { return nil }
        var pixels = [UInt8](repeating: 0, count: columns * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: columns, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: columns * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(source, in: CGRect(x: 0, y: 0, width: columns, height: 1))
            return true
        }
        guard drawn else { return nil }
        return black((0..<columns).map { SIMD3(Float(pixels[$0 * 4]), Float(pixels[$0 * 4 + 1]), Float(pixels[$0 * 4 + 2])) })
    }

    /// The bottom edge of a video frame (BGRA).
    static func edge(of frame: CVPixelBuffer) -> [SIMD3<Float>]? {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return nil }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame), stride = CVPixelBufferGetBytesPerRow(frame)
        guard width >= columns, height > 8 else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let last = height - 1 - height / 100, first = last - height / 50
        return black((0..<columns).map { column -> SIMD3<Float> in
            var sum = SIMD3<Float>(), count: Float = 0
            for y in first...last {
                for x in (column * width / columns)..<((column + 1) * width / columns) {
                    let at = y * stride + x * 4
                    sum += SIMD3(Float(bytes[at + 2]), Float(bytes[at + 1]), Float(bytes[at]))
                    count += 1
                }
            }
            return sum / max(count, 1)
        })
    }

    /// A black edge has a little noise from compression; it becomes true black, which OLED screens turn off.
    private static func black(_ edge: [SIMD3<Float>]) -> [SIMD3<Float>] {
        edge.allSatisfy { $0.max() <= 16 } ? [SIMD3<Float>](repeating: .zero, count: edge.count) : edge
    }

    static func image(from edge: [SIMD3<Float>]) -> CGImage? {
        var pixels = [UInt8](repeating: 255, count: columns * rows * 4)
        for row in 0..<rows {
            let kernel = kernels[row]
            let vivid = 1 + 0.35 * min(1, Float(row) / Float(rows - 1) * 2)  // blended colours turn grey otherwise
            for column in 0..<columns {
                var sum = SIMD3<Float>(), weight: Float = 0
                for offset in (1 - kernel.count)..<kernel.count {
                    let share = kernel[abs(offset)]
                    sum += share * edge[min(max(column + offset, 0), columns - 1)]
                    weight += share
                }
                sum /= weight
                let grey = SIMD3<Float>(repeating: (sum.x + sum.y + sum.z) / 3)
                let color = (grey + (sum - grey) * vivid).clamped(lowerBound: .zero, upperBound: SIMD3(repeating: 255))
                let at = (row * columns + column) * 4
                pixels[at] = UInt8(color.x)
                pixels[at + 1] = UInt8(color.y)
                pixels[at + 2] = UInt8(color.z)
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: columns, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: columns * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// A picture for `MeltingArt`, with the flow below it, made once.
struct MeltingStill: Equatable {
    let image: UIImage
    let flow: CGImage?
    /// How light its bottom edge is, 0 (black) to 1 (white).
    let light: Double
    /// How mixed the edge's colours are, 0 to 1: many small ones are darkened more, or they would look like stripes.
    let busy: Double

    init(_ image: UIImage) {
        self.image = image
        guard let edge = image.cgImage.flatMap({ ArtFlow.edge(of: $0) }) else {
            (flow, light, busy) = (nil, 1, 0)
            return
        }
        flow = ArtFlow.image(from: edge)
        light = edge.reduce(0.0) { $0 + 0.2126 * Double($1.x) + 0.7152 * Double($1.y) + 0.0722 * Double($1.z) } / Double(edge.count) / 255
        var change = 0.0
        for (one, next) in zip(edge, edge.dropFirst()) {
            change += Double(abs(one.x - next.x) + abs(one.y - next.y) + abs(one.z - next.z)) / 3
        }
        busy = min(1, max(0, (change / Double(edge.count - 1) / 255 - 0.05) / 0.08))
    }

    /// The first frame of an animated cover.
    static func frame(of video: URL) async -> MeltingStill? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 600, height: 800)
        guard let frame = try? await generator.image(at: .zero) else { return nil }
        return MeltingStill(UIImage(cgImage: frame.image))
    }
}

/// A cover from edge to edge whose bottom colours flow on down the screen. An animated cover's flow moves with it.
struct MeltingArt: View {
    let still: MeltingStill?
    var video: URL?
    var isPlaying = true
    /// The video covers the whole view instead, behind the lyrics and the queue.
    var fills = false
    /// How dark the far end is, 1 being black.
    let endDarkness: Double
    /// How far the flow goes below the cover, in widths. Nil fills the whole view.
    var fall: CGFloat?

    /// Where the flow starts to replace the cover, in heights of the cover.
    static let seam: CGFloat = 0.86

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let cover = width * (video == nil ? 1 : 4 / 3)
            let height = fall.map { min(geometry.size.height, cover + width * $0) } ?? geometry.size.height
            ZStack(alignment: .top) {
                Color.black
                if let video {
                    MotionArtworkView(url: video, isPlaying: isPlaying, flows: true, fills: fills, firstFlow: still?.flow)
                } else if let still {
                    Image(uiImage: still.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width, height: cover)
                        .clipped()
                    if let flow = still.flow, height > cover * Self.seam {
                        let length = height - cover * Self.seam
                        Image(decorative: flow, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: width, height: length)
                            .mask {
                                LinearGradient(stops: Self.fade(over: cover * (1 - Self.seam) / length), startPoint: .top, endPoint: .bottom)
                            }
                            .offset(y: cover * Self.seam)
                    }
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 80))
                        .foregroundStyle(.white.opacity(0.3))
                        .frame(width: width, height: cover)
                }
                if !fills { shade(end: min(1, cover / max(height, 1))).transition(.opacity) }
            }
            .frame(width: width, height: height, alignment: .top)
            .clipped()
        }
        .accessibilityHidden(true)
    }

    private static func fade(over part: CGFloat) -> [Gradient.Stop] {
        let part = min(part, 1)
        return [.init(color: .clear, location: 0), .init(color: .black.opacity(0.16), location: part * 0.25),
                .init(color: .black.opacity(0.5), location: part * 0.5), .init(color: .black.opacity(0.84), location: part * 0.75),
                .init(color: .black, location: part)]
    }

    /// Dark enough for white text on any cover, and one gradient over cover and flow, so no edge shows.
    private func shade(end: CGFloat) -> some View {
        let busy = still?.busy ?? 0
        var base = max(0.15, 1 - 0.3 / max(still?.light ?? 0, 0.01))
        base += (max(base, 0.8) - base) * busy
        let far = max(base, endDarkness, 0.92 * busy)
        return LinearGradient(stops: [.init(color: .clear, location: 0),
                                      .init(color: .clear, location: end * 0.5),
                                      .init(color: .black.opacity(base * 0.8), location: end * 0.85),
                                      .init(color: .black.opacity(base), location: end),
                                      .init(color: .black.opacity(far), location: 1)],
                              startPoint: .top, endPoint: .bottom)
    }
}
