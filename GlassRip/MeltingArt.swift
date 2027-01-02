import AVFoundation
import SwiftUI
import UIKit

/// The colours along an edge of a cover, running straight on past it as stripes.
enum ArtFlow {
    static let columns = 96

    /// How much of a clip's top and bottom is never shown: Apple's clips can have a black row there, which would
    /// lie across the screen as a thin line.
    static let blackRows: CGFloat = 0.007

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

    /// The bottom or top edge of a video frame (BGRA). `rows` is the stretch of its height that shows.
    static func edge(of frame: CVPixelBuffer, rows: (top: CGFloat, part: CGFloat), top: Bool = false) -> [SIMD3<Float>]? {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return nil }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame), stride = CVPixelBufferGetBytesPerRow(frame)
        guard width >= columns, height > 8 else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let start = Int((CGFloat(height) * rows.top).rounded(.up))
        let shown = min(height - start, Int(CGFloat(height) * rows.part))
        guard shown > 8 else { return nil }
        let first = top ? start + shown / 100 : start + shown - 1 - shown / 100 - shown / 50
        let last = first + shown / 50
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

    /// A parental advisory label, or a bit of lettering, would run down the screen as a dark stripe. Where nearly the
    /// whole edge has one colour, a short stretch of another one inside it takes that colour too. A stretch that
    /// reaches the side of the cover is part of the picture and stays.
    private static func evened(_ edge: [SIMD3<Float>]) -> [SIMD3<Float>] {
        func middle(_ part: (SIMD3<Float>) -> Float) -> Float { edge.map(part).sorted()[edge.count / 2] }
        let common = SIMD3<Float>(middle { $0.x }, middle { $0.y }, middle { $0.z })
        let fits = edge.map { color -> Bool in
            let away = color - common
            return max(abs(away.x), abs(away.y), abs(away.z)) <= 28
        }
        guard fits.filter({ $0 }).count * 4 >= edge.count * 3 else { return edge }
        var even = edge, start = 0
        while start < edge.count {
            guard !fits[start] else { start += 1; continue }
            var end = start
            while end < edge.count, !fits[end] { end += 1 }
            if start > 0, end < edge.count, end - start <= edge.count / 5 {
                for column in max(0, start - 2)..<min(edge.count, end + 2) { even[column] = common }
            }
            start = end
        }
        return even
    }

    /// Whether black text reads clearly better than white over these colours when they aren't darkened. It is
    /// judged by the worst spot for each: the brightest colours for white, the darkest for black. White stays
    /// unless it is hard to read somewhere and black is much better everywhere.
    static func blackReadsBetter(on edge: [SIMD3<Float>]) -> Bool {
        func luminance(_ color: SIMD3<Float>) -> Float {
            func linear(_ value: Float) -> Float {
                let v = value / 255
                return v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(color.x) + 0.7152 * linear(color.y) + 0.0722 * linear(color.z)
        }
        guard !edge.isEmpty else { return false }
        let sorted = edge.map(luminance).sorted()
        let white = 1.05 / (sorted[sorted.count * 9 / 10] + 0.05)  // contrast ratios, as WCAG counts them
        let black = (sorted[sorted.count / 10] + 0.05) / 0.05
        // Black has to read over the darkest colours too: over half white and half black, neither does.
        return white < 3 && black >= 3 && black > white * 1.5
    }

    /// Where black text reads better than white over a full-screen clip: over the title and the transport buttons,
    /// and over the volume bar and the buttons under it. They are judged apart, as a picture can be dark behind one and
    /// light behind the other. Each goes by a few frames from across the clip: white stays unless all of them agree.
    static func blackReadsBetter(over video: URL) async -> (upper: Bool, lower: Bool) {
        let asset = AVURLAsset(url: video)
        guard let duration = try? await asset.load(.duration) else { return (false, false) }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 300, height: 600)
        var black = (upper: true, lower: true)
        for part in [0, 0.25, 0.5, 0.75] {
            let time = CMTimeMultiplyByFloat64(duration, multiplier: part)
            guard let frame = try? await generator.image(at: time).image else { return (false, false) }
            black.upper = black.upper && reads(frame, from: 0.53, to: 0.80)
            black.lower = black.lower && reads(frame, from: 0.83, to: 0.97)
        }
        return black
    }

    /// Whether black reads better on the part of a frame between these heights of the screen. The clip fills the
    /// screen, so a wider one shows only its middle.
    private static func reads(_ frame: CGImage, from top: CGFloat, to bottom: CGFloat) -> Bool {
        let width = CGFloat(frame.width), height = CGFloat(frame.height), side = 24
        let screen: CGFloat = 0.46  // an iPhone's width over its height
        let seen = min(width, height * screen)
        let area = CGRect(x: (width - seen) / 2 + seen * 0.1, y: height * top,
                          width: seen * 0.8, height: height * (bottom - top))
        guard let source = frame.cropping(to: area) else { return false }
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(source, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        return blackReadsBetter(on: stride(from: 0, to: pixels.count, by: 4).map {
            SIMD3<Float>(Float(pixels[$0]), Float(pixels[$0 + 1]), Float(pixels[$0 + 2]))
        })
    }

    static func light(_ color: SIMD3<Float>) -> Float {
        (0.2126 * color.x + 0.7152 * color.y + 0.0722 * color.z) / 255
    }

    /// How soft the stripes are at the start and at the end, in columns: more of it turned a cover of many colours
    /// into plain brown.
    private static let softness: ClosedRange<Float> = 1.1...7

    private static func softness(_ row: Int, of rows: Int) -> Float {
        let way = pow(Float(row) / Float(max(rows - 1, 1)), 1.6)
        return softness.lowerBound + (softness.upperBound - softness.lowerBound) * way
    }

    /// Stripes that get softer the further down they go. `melt` lies over their start.
    static func image(from edge: [SIMD3<Float>], rows: Int = 32) -> CGImage? {
        picture((0..<rows).map { softened(edge, by: softness($0, of: rows)) })
    }

    /// The same above the cover, softer going up.
    static func above(_ edge: [SIMD3<Float>], rows: Int = 32) -> CGImage? {
        picture((0..<rows).reversed().map { softened(edge, by: softness($0, of: rows)) })
    }

    /// Only the last row of `image`: what the flow has become at its end.
    static func end(of edge: [SIMD3<Float>]) -> CGImage? {
        let last = softened(edge, by: softness.upperBound)
        return picture([last, last])
    }

    // MARK: The melt

    /// How far the melt reaches past the cover, in widths.
    static let reach: CGFloat = 0.14
    /// How much of the cover it repeats, in widths. Little enough to leave out a label or lettering near the edge.
    private static let depth: Float = 0.014

    /// The cover's last rows, mirrored past its edge so that no line shows where it ends: as sharp as the cover there,
    /// quickly softer, and gone after `reach`, where only the stripes are left.
    static func melt(_ image: CGImage, top: Bool = false) -> CGImage? {
        let width = image.width
        let deep = min(image.height, Int(Float(width) * depth) + 3)
        guard width >= 32, let strip = image.cropping(to: CGRect(x: 0, y: top ? 0 : image.height - deep, width: width, height: deep)) else { return nil }
        var pixels = [UInt8](repeating: 0, count: width * deep * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: deep, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(strip, in: CGRect(x: 0, y: 0, width: width, height: deep))
            return true
        }
        guard drawn else { return nil }
        return pixels.withUnsafeBufferPointer { source in
            melt(source.baseAddress!, width: width, deep: deep, stride: width * 4, top: top, blueFirst: false)
        }
    }

    /// The bottom or top of the stretch of a video frame (BGRA) that shows.
    static func melt(_ frame: CVPixelBuffer, rows: (top: CGFloat, part: CGFloat), top: Bool = false) -> CGImage? {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return nil }
        let width = CVPixelBufferGetWidth(frame), height = CVPixelBufferGetHeight(frame), stride = CVPixelBufferGetBytesPerRow(frame)
        let deep = Int(Float(width) * depth) + 3
        let start = Int((CGFloat(height) * rows.top).rounded(.up))
        let shown = min(height - start, Int(CGFloat(height) * rows.part))
        guard width >= 32, shown > deep else { return nil }
        let bytes = base.assumingMemoryBound(to: UInt8.self) + (top ? start : start + shown - deep) * stride
        return melt(UnsafePointer(bytes), width: width, deep: deep, stride: stride, top: top, blueFirst: true)
    }

    /// `source`: the `deep` rows of the cover along its edge, from the top.
    private static func melt(_ source: UnsafePointer<UInt8>, width: Int, deep: Int, stride: Int, top: Bool, blueFirst: Bool) -> CGImage? {
        let rows = max(2, Int(CGFloat(width) * reach))
        var pixels = [UInt8](repeating: 0, count: width * rows * 4)
        var line = [SIMD3<Float>](repeating: .zero, count: width)
        for row in 0..<rows {
            let away = Float(row) / Float(width)
            // Slower and slower into the cover, so what is mirrored is drawn out instead of looking like a reflection.
            let into = min(depth * (1 - exp(-away / depth)) * Float(width), Float(deep - 2))
            let whole = Int(into), part = into - Float(whole)
            let first = top ? whole : deep - 1 - whole, second = top ? whole + 1 : deep - 2 - whole
            for column in 0..<width {
                let a = source + first * stride + column * 4, b = source + second * stride + column * 4
                let near = SIMD3<Float>(Float(a[0]), Float(a[1]), Float(a[2]))
                let far = SIMD3<Float>(Float(b[0]), Float(b[1]), Float(b[2]))
                line[column] = near + (far - near) * part
            }
            let way = Float(row) / Float(rows)
            blur(&line, by: 0.055 * Float(width) * pow(way, 1.1))
            let alpha = 1 - way * way * (3 - 2 * way)
            let start = (top ? rows - 1 - row : row) * width * 4
            for column in 0..<width {
                let color = line[column] * alpha, at = start + column * 4
                pixels[at] = UInt8(min(max(blueFirst ? color.z : color.x, 0), 255))
                pixels[at + 1] = UInt8(min(max(color.y, 0), 255))
                pixels[at + 2] = UInt8(min(max(blueFirst ? color.x : color.z, 0), 255))
                pixels[at + 3] = UInt8(alpha * 255)
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: rows, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Three running averages in a row are as good as a Gaussian blur, however wide it is.
    private static func blur(_ line: inout [SIMD3<Float>], by sigma: Float) {
        guard sigma >= 0.3 else { return }
        let count = line.count
        let radius = min((sqrt(4 * sigma * sigma + 1) - 1) / 2, Float(count - 2))
        let whole = Int(radius), part = radius - Float(whole), size = 2 * radius + 1
        func mirrored(_ index: Int) -> Int { index < 0 ? -index - 1 : index >= count ? 2 * count - 1 - index : index }
        for _ in 0..<3 {
            let from = line
            var sum = SIMD3<Float>()
            for index in -whole...whole { sum += from[mirrored(index)] }
            for column in 0..<count {
                let left = from[mirrored(column - whole - 1)], right = from[mirrored(column + whole + 1)]
                line[column] = (sum + (left + right) * part) / size
                sum += right - from[mirrored(column - whole)]
            }
        }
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

/// A picture for `MeltingArt`, with what goes on past its edges, made once.
struct MeltingStill: Equatable {
    let image: UIImage
    /// How much of the cover's top and bottom is a thin rim the art has of its own, as a share of the width. It would
    /// show as a faint line where the cover ends, so the colours from just inside go over it.
    let rim: CGFloat
    /// The stripes below, and the melt between the cover and them.
    let flow: CGImage?
    let melt: CGImage?
    /// The same above it.
    let top: CGImage?
    let topMelt: CGImage?
    /// The flow's colours where it ends, for the rest of a long page.
    let end: CGImage?
    /// A white cover, with a white bottom edge: the text over it is black.
    let isLight: Bool
    /// With "Darken Bottom of Player" off, black text reads better than white over this cover's colours.
    let readsBlack: Bool
    /// How dark the flow has to be for white text. None over dark colours, which stay as they are.
    let shade: Double
    /// Parts of the flow are too light for white text, however dark the rest of it is.
    let glares: Bool
    /// The same two questions about the colours behind the status bar.
    let topReadsBlack: Bool
    let topGlares: Bool

    /// `clean` is the same cover without a parental advisory label; only the stripes come from it. `aspect` is the
    /// shape it is shown in, as width by height: a wider or taller picture is cut to it.
    init(_ image: UIImage, clean: UIImage? = nil, aspect: CGFloat = 1) {
        self.image = image
        let whole = image.cgImage.map { Self.cut($0, to: aspect) }
        let share = whole.map { Self.rim(of: $0) } ?? 0
        func inner(_ picture: CGImage) -> CGImage {
            let rows = (CGFloat(picture.height) * share).rounded(.up)
            return picture.cropping(to: CGRect(x: 0, y: rows, width: CGFloat(picture.width), height: CGFloat(picture.height) - 2 * rows)) ?? picture
        }
        rim = share / aspect
        let shown = whole.map(inner)
        let plain = clean?.cgImage.map { inner(Self.cut($0, to: aspect)) }
        guard let shown, let edge = ArtFlow.edge(of: plain ?? shown) else {
            (flow, melt, top, topMelt, end, isLight, readsBlack, shade, glares) = (nil, nil, nil, nil, nil, false, false, 0.4, false)
            (topReadsBlack, topGlares) = (false, false)
            return
        }
        let picture = plain ?? shown
        melt = ArtFlow.melt(shown)
        topMelt = ArtFlow.melt(shown, top: true)
        let topEdge = ArtFlow.edge(of: picture, top: true) ?? []
        top = topEdge.isEmpty ? nil : ArtFlow.above(topEdge)
        topReadsBlack = ArtFlow.blackReadsBetter(on: topEdge)
        topGlares = (topEdge.map { ArtFlow.light($0) }.max() ?? 0) > 0.58
        flow = ArtFlow.image(from: edge)
        end = ArtFlow.end(of: edge)
        let lights = edge.map { ArtFlow.light($0) }.sorted()
        // Nine tenths of the edge are bright, and so is the picture as a whole.
        isLight = lights[lights.count / 10] > 0.75 && ArtFlow.light(of: picture) > 0.5
        readsBlack = isLight || ArtFlow.blackReadsBetter(on: edge)
        shade = isLight ? 0 : max(0, 1 - 0.42 / max(Double(lights[lights.count * 3 / 4]), 0.01))
        glares = !isLight && lights[lights.count * 9 / 10] > 0.58
    }

    /// The share of the height, at the top and at the bottom alike, taken by rows that stand out from the picture just
    /// inside them: a highlight or a border. At most 3.5%, and nothing when the edges match.
    private static func rim(of picture: CGImage) -> CGFloat {
        let columns = 8, rows = 200, most = 7
        var pixels = [UInt8](repeating: 0, count: columns * rows * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: columns, height: rows, bitsPerComponent: 8,
                                          bytesPerRow: columns * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(picture, in: CGRect(x: 0, y: 0, width: columns, height: rows))
            return true
        }
        guard drawn else { return 0 }
        func color(_ row: Int) -> SIMD3<Float> {
            var sum = SIMD3<Float>()
            for column in 0..<columns {
                let at = (row * columns + column) * 4
                sum += SIMD3<Float>(Float(pixels[at]), Float(pixels[at + 1]), Float(pixels[at + 2]))
            }
            return sum / Float(columns)
        }
        func depth(_ row: (Int) -> Int) -> Int {
            let inside = (color(row(most)) + color(row(most + 1)) + color(row(most + 2))) / 3
            let odd = (0..<most).last { index in
                let away = color(row(index)) - inside
                return max(abs(away.x), abs(away.y), abs(away.z)) > 14
            }
            return odd.map { $0 + 1 } ?? 0
        }
        return CGFloat(max(depth { $0 }, depth { rows - 1 - $0 })) / CGFloat(rows)
    }

    /// The middle of a picture, in the shape it is shown in.
    private static func cut(_ picture: CGImage, to aspect: CGFloat) -> CGImage {
        let width = CGFloat(picture.width), height = CGFloat(picture.height)
        let size = width > height * aspect ? CGSize(width: (height * aspect).rounded(), height: height)
            : CGSize(width: width, height: (width / aspect).rounded())
        guard abs(size.width - width) > 2 || abs(size.height - height) > 2 else { return picture }
        let middle = CGRect(x: ((width - size.width) / 2).rounded(), y: ((height - size.height) / 2).rounded(), width: size.width, height: size.height)
        return picture.cropping(to: middle) ?? picture
    }

    /// Made away from the main thread: it takes a few hundredths of a second.
    static func make(_ image: UIImage, clean: UIImage? = nil, aspect: CGFloat = 1) async -> MeltingStill {
        await Task.detached(priority: .userInitiated) { MeltingStill(image, clean: clean, aspect: aspect) }.value
    }

    /// The first frame of an animated cover, in the shape it is shown in. With `from`, the clip fills that height
    /// (in widths) and its top shows.
    static func frame(of video: URL, aspect: CGFloat = 0.75, from full: CGFloat? = nil) async -> MeltingStill? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: video))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 600, height: 800)
        guard let frame = try? await generator.image(at: .zero) else { return nil }
        // Without the black rows at the top and bottom, as the video is shown.
        var picture = cut(frame.image, to: full.map { 1 / $0 } ?? aspect)
        let black = (CGFloat(picture.height) * ArtFlow.blackRows).rounded(.up)
        var height = CGFloat(picture.height) - 2 * black
        if full != nil { height = min(height, (CGFloat(picture.width) / aspect).rounded()) }
        picture = picture.cropping(to: CGRect(x: 0, y: black, width: CGFloat(picture.width), height: height)) ?? picture
        return await make(UIImage(cgImage: picture), aspect: aspect)
    }
}

/// A cover's colours going on up from `edge`, where its picture starts, farther than a page can be pulled down.
struct MeltingAbove: View {
    let still: MeltingStill
    let width: CGFloat
    let edge: CGFloat

    static let rise: CGFloat = 1200

    var body: some View {
        ZStack(alignment: .bottom) {
            if let top = still.top {
                Image(decorative: top, scale: 1).resizable().interpolation(.high).frame(width: width, height: Self.rise + edge)
            }
            if let melt = still.topMelt {
                Image(decorative: melt, scale: 1).resizable().interpolation(.high).frame(width: width, height: width * ArtFlow.reach)
            }
        }
        .offset(y: -Self.rise)
        .accessibilityHidden(true)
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

/// A cover from edge to edge whose colours flow on past it, down the screen and up behind the status bar. An animated
/// cover's flow moves with it.
struct MeltingArt: View {
    let still: MeltingStill?
    var video: URL?
    /// The clip takes a still cover's place, square and below the status bar, and its colours flow up from it too.
    var videoIsSquare = false
    var isPlaying = true
    /// How far the flow goes below the cover, in widths. Nil fills the whole view.
    var fall: CGFloat?
    /// How far down a still cover starts. An animated one, made to fill a screen, always starts at the top.
    var drop: CGFloat = 0
    /// How much of the view has to stay free below the cover. A shorter phone's cover starts higher for it.
    var room: CGFloat = 0
    /// Whether the flow below the cover is darkened for white text.
    var darkens = true
    /// Whether colours too light for a white clock come down behind the status bar.
    var shadesTop = false

    /// The height of an album page's animated cover, in widths. The clip is 3:4 and loses the rest from its bottom.
    static let canvas: CGFloat = 1.1

    /// Just below the status bar and the Dynamic Island, so neither covers a part of a still cover.
    @MainActor static var statusBar: CGFloat {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        return scene?.keyWindow?.safeAreaInsets.top ?? 0
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let square = video == nil || videoIsSquare
            let cover = width * (square ? 1 : Self.canvas)
            let start = square ? min(drop, max(0, geometry.size.height - cover - room)) : 0
            let rim = video == nil ? (still?.rim ?? 0) * width : 0  // covered by the colours
            let seam = start + cover - rim
            let height = fall.map { min(geometry.size.height, seam + width * $0) } ?? geometry.size.height
            ZStack(alignment: .top) {
                Color.paper
                if let video {
                    if let end = still?.end { Image(decorative: end, scale: 1).resizable().interpolation(.high) }
                    MotionArtworkView(url: video, isPlaying: isPlaying, flows: true, start: start, shape: square ? 1 : Self.canvas,
                                      full: square ? 1 : 4 / 3, first: still)
                } else if let still {
                    if height > seam {
                        layer(still.flow, width, height - seam + 1).offset(y: seam - 1)  // starts under the cover: no gap
                        layer(still.melt, width, width * ArtFlow.reach).offset(y: seam)
                    }
                    Image(uiImage: still.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width, height: cover)
                        .clipped()
                        .mask { Rectangle().padding(.vertical, rim) }
                        .offset(y: start)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: 80))
                        .foregroundStyle(.ink.opacity(0.3))
                        .frame(width: width, height: cover)
                        .offset(y: start)
                }
                // A clip can turn lighter after its first frame, so the text over one always gets some shade.
                if darkens, let shade = still.map({ videoIsSquare ? max($0.shade, $0.isLight ? 0.6 : 0.35) : $0.shade }), shade > 0 { darkening(shade, from: seam / max(height, 1), width / max(height, 1)) }
                // White text over a cover that is light in places: only what is too light comes down, and dark colours
                // stay as they are. This holds with darkening off too, unless the text turns black instead.
                if let still, !still.isLight, darkens || (still.glares && !still.readsBlack) {
                    if video == nil {
                        darkening(1, from: seam / max(height, 1), width / max(height, 1), color: Color(white: 0.46)).blendMode(.darken)
                    } else if !darkens {  // a blend doesn't reach into the video: an even shade instead
                        darkening(0.5, from: seam / max(height, 1), width / max(height, 1))
                    }
                }
            }
            .frame(width: width, height: height, alignment: .top)
            .clipped()
            .overlay(alignment: .top) {
                if let still, !videoIsSquare, start > 0 || fall != nil || rim > 0 {
                    MeltingAbove(still: still, width: width, edge: start + rim)
                }
            }
            .overlay(alignment: .top) {
                if shadesTop, video == nil, let still, still.topGlares, !still.topReadsBlack {
                    LinearGradient(stops: [.init(color: Color(white: 0.46), location: 0), .init(color: Color(white: 0.46), location: 0.55),
                                           .init(color: Color(white: 0.46).opacity(0), location: 1)], startPoint: .top, endPoint: .bottom)
                        .frame(width: width, height: start + width * 0.08)
                        .blendMode(.darken)
                }
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func layer(_ picture: CGImage?, _ width: CGFloat, _ height: CGFloat) -> some View {
        if let picture {
            Image(decorative: picture, scale: 1).resizable().interpolation(.high).frame(width: width, height: height)
        }
    }

    /// One soft gradient that ends just below the cover, where the title is, and is even from there on. It starts over
    /// the last bit of the cover, so no band shows. `end` is where the cover ends and `width` how wide it is, both in
    /// heights of the view.
    private func darkening(_ shade: Double, from end: CGFloat, _ width: CGFloat, color: Color = .black) -> some View {
        let steps: [Double] = [0, 0.1, 0.25, 0.4, 0.5, 0.6, 0.75, 0.9, 1]
        return LinearGradient(stops: steps.map { step -> Gradient.Stop in
            let eased = step * step * (3 - 2 * step)
            return Gradient.Stop(color: color.opacity(shade * eased), location: min(1, max(0, end + width * (0.18 * step - 0.13))))
        }, startPoint: .top, endPoint: .bottom)
    }
}
