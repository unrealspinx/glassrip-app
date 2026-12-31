import AVFoundation
import SwiftUI

/// The colours along an edge of a cover, running straight on past it as stripes.
enum ArtFlow {
    static let columns = 96

    /// The bottom or top edge of a picture, just inside the outermost rows, which can hold a border.
    static func edge(of image: CGImage, top: Bool = false) -> [SIMD3<Float>]? {
        let height = CGFloat(image.height)
        let strip = CGRect(x: 0, y: (height * (top ? 0.005 : 0.983)).rounded(.down), width: CGFloat(image.width),
                           height: max(1, (height * 0.012).rounded()))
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
        var edge: [SIMD3<Float>] = []
        for column in 0..<columns {
            let at = column * 4
            let red = Float(pixels[at]), green = Float(pixels[at + 1]), blue = Float(pixels[at + 2])
            edge.append(SIMD3<Float>(red, green, blue))
        }
        return evened(edge)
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
        return evened((0..<columns).map { column -> SIMD3<Float> in
            var sum = SIMD3<Float>(), count: Float = 0
            for y in first...last {
                for x in (column * width / columns)..<((column + 1) * width / columns) {
                    let at = y * stride + x * 4
                    let red = Float(bytes[at + 2]), green = Float(bytes[at + 1]), blue = Float(bytes[at])
                    sum += SIMD3<Float>(red, green, blue)
                    count += 1
                }
            }
            return sum / max(count, 1)
        })
    }

    /// Where nearly the whole edge has one colour, the rest takes it too: a parental advisory label in the corner,
    /// or a bit of lettering, would otherwise run down the screen as a dark stripe.
    private static func evened(_ edge: [SIMD3<Float>]) -> [SIMD3<Float>] {
        func middle(_ part: (SIMD3<Float>) -> Float) -> Float { edge.map(part).sorted()[edge.count / 2] }
        let common = SIMD3<Float>(middle { $0.x }, middle { $0.y }, middle { $0.z })
        let fits = edge.map { color -> Bool in
            let away = color - common
            return max(abs(away.x), abs(away.y), abs(away.z)) <= 28
        }
        guard fits.filter({ $0 }).count * 4 >= edge.count * 3 else { return edge }
        return edge.indices.map { column in  // and the columns beside it, which have a little of it
            let near = max(0, column - 2)...min(edge.count - 1, column + 2)
            return fits[near].allSatisfy { $0 } ? edge[column] : common
        }
    }

    static func light(_ color: SIMD3<Float>) -> Float {
        (0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z) / 255
    }

    /// How soft the stripes are at the end, in columns: more of it turned a cover of many colours into plain brown.
    private static let softest: Float = 7

    /// Stripes as sharp as the cover where they start, softer the further down they get.
    static func image(from edge: [SIMD3<Float>], rows: Int = 32) -> CGImage? {
        picture((0..<rows).map { softened(edge, by: softest * pow(Float($0) / Float(max(rows - 1, 1)), 1.6)) })
    }

    /// The same above the cover: sharp at the bottom, where it starts, and softer going up.
    static func above(_ edge: [SIMD3<Float>], rows: Int = 32) -> CGImage? {
        picture((0..<rows).reversed().map { softened(edge, by: softest * pow(Float($0) / Float(max(rows - 1, 1)), 1.6)) })
    }

    /// Only the last row of `image`: what the flow has become at its end.
    static func end(of edge: [SIMD3<Float>]) -> CGImage? {
        let last = softened(edge, by: softest)
        return picture([last, last])
    }

    private static func softened(_ edge: [SIMD3<Float>], by sigma: Float) -> [SIMD3<Float>] {
        guard sigma >= 0.3 else { return edge }
        let reach = Int(sigma * 2.5) + 1, count = edge.count
        let weights = (0...reach).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        return (0..<count).map { column -> SIMD3<Float> in
            var sum = SIMD3<Float>(), total: Float = 0
            for offset in -reach...reach {
                var at = abs(column + offset)  // the edges mirror
                if at >= count { at = max(0, 2 * count - 1 - at) }
                let weight = weights[abs(offset)]
                sum += edge[at] * weight
                total += weight
            }
            return sum / total
        }
    }

    private static func picture(_ rows: [[SIMD3<Float>]]) -> CGImage? {
        var pixels = [UInt8](repeating: 255, count: columns * rows.count * 4)
        for (row, colors) in rows.enumerated() {
            for (column, color) in colors.enumerated() {
                let at = (row * columns + column) * 4
                pixels[at] = UInt8(min(max(color.x, 0), 255))
                pixels[at + 1] = UInt8(min(max(color.y, 0), 255))
                pixels[at + 2] = UInt8(min(max(color.z, 0), 255))
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: columns, height: rows.count, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: columns * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// How light a whole picture is, 0 to 1.
    static func light(of image: CGImage) -> Float {
        let side = 16
        var pixels = [UInt8](repeating: 0, count: side * side)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                                          space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
        return pixels.reduce(0) { $0 + Float($1) } / Float(side * side * 255)
    }
}

/// A picture for `MeltingArt`, with the flow below it, made once.
struct MeltingStill: Equatable {
    let image: UIImage
    let flow: CGImage?
    /// The top edge's colours, which go on above a page pulled down.
    let top: CGImage?
    /// The flow's colours where it ends, for the rest of a long page.
    let end: CGImage?
    /// A white cover, with a white bottom edge: the text over it is black.
    let isLight: Bool
    /// How dark the flow has to be for white text. None over dark colours, which stay as they are.
    let shade: Double

    /// `clean` is the same cover without a parental advisory label; only the flow comes from it.
    init(_ image: UIImage, clean: UIImage? = nil) {
        self.image = image
        guard let picture = (clean ?? image).cgImage, let edge = ArtFlow.edge(of: picture) else {
            (flow, top, end, isLight, shade) = (nil, nil, nil, false, 0.4)
            return
        }
        top = ArtFlow.edge(of: picture, top: true).flatMap { ArtFlow.above($0) }
        flow = ArtFlow.image(from: edge)
        end = ArtFlow.end(of: edge)
        let lights = edge.map { ArtFlow.light($0) }.sorted()
        // Nine tenths of the edge are bright, and so is the picture as a whole.
        isLight = lights[lights.count / 10] > 0.75 && ArtFlow.light(of: picture) > 0.5
        shade = isLight ? 0 : max(0, 1 - 0.42 / max(Double(lights[lights.count * 3 / 4]), 0.01))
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

/// The colours a cover's flow ends in, over the whole view: they go on behind a page longer than the flow.
struct MeltingEnd: View {
    let still: MeltingStill?

    var body: some View {
        ZStack {
            Color.paper
            if let end = still?.end {
                Image(decorative: end, scale: 1).resizable().interpolation(.high)
                Color.black.opacity(still?.shade ?? 0)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A cover from edge to edge whose bottom colours flow on down the screen. An animated cover's flow moves with it.
struct MeltingArt: View {
    let still: MeltingStill?
    var video: URL?
    /// How far the flow goes below the cover, in widths. Nil fills the whole view.
    var fall: CGFloat?

    /// Where the flow starts, in heights of the cover: right at its end, so the cover is shown whole.
    static let seam: CGFloat = 1
    /// How far the colours go above a page that is pulled down: more than it can be pulled.
    private static let rise: CGFloat = 1200

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let cover = width * (video == nil ? 1 : 4 / 3)
            let height = fall.map { min(geometry.size.height, cover + width * $0) } ?? geometry.size.height
            ZStack(alignment: .top) {
                Color.paper
                if let video {
                    if let end = still?.end { Image(decorative: end, scale: 1).resizable().interpolation(.high) }
                    MotionArtworkView(url: video, isPlaying: true, flows: true, firstFlow: still?.flow)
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
                            .offset(y: cover * Self.seam)
                    }
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 80))
                        .foregroundStyle(.ink.opacity(0.3))
                        .frame(width: width, height: cover)
                }
                if let shade = still?.shade, shade > 0 { darkening(shade, from: cover / max(height, 1), width / max(height, 1)) }
            }
            .frame(width: width, height: height, alignment: .top)
            .clipped()
            .overlay(alignment: .top) {
                if fall != nil, let top = still?.top {
                    Image(decorative: top, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: width, height: Self.rise)
                        .offset(y: -Self.rise)
                }
            }
        }
        .accessibilityHidden(true)
    }

    /// One soft gradient below the cover, even from there on, so no band shows. The cover itself isn't darkened.
    /// `end` is where the cover ends and `width` how wide it is, both in heights of the view.
    private func darkening(_ shade: Double, from end: CGFloat, _ width: CGFloat) -> some View {
        let steps: [Double] = [0, 0.1, 0.25, 0.4, 0.5, 0.6, 0.75, 0.9, 1]
        return LinearGradient(stops: steps.map { step -> Gradient.Stop in
            let eased = step * step * (3 - 2 * step)
            return Gradient.Stop(color: .black.opacity(shade * eased), location: min(1, end + width * 0.18 * step))
        }, startPoint: .top, endPoint: .bottom)
    }
}
