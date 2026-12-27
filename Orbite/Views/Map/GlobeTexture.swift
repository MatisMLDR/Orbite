import AppKit
import ImageIO
import MapKit
import UniformTypeIdentifiers

/// The Plan map wrapped around the globe: the whole Mercator map in one square image, put together from MapKit
/// snapshots (it will not draw more than half of the map at once) and kept in the caches folder. It holds one
/// scale, for the globe seen from afar: closer, GlobeDetail lays sharper pieces over it.
nonisolated enum GlobeTexture {
    private static let version = 2

    @MainActor
    static func load(dark: Bool) async -> CGImage? {
        let url = cacheURL(dark: dark)
        if let cached = await read(url) { return cached }
        // Each snapshot reaches a little past its ninth of the map: a label that straddles two of them is drawn
        // by both in the same place, and shows whole where they meet. Compose one tile at a time to halve peak RAM.
        let map = GlobeCloseUp.worldMapWidth, perRadian = map / (2 * .pi), side = map / 3, overlap = 128.0
        let end = ((.pi - MercatorRect.end) * perRadian).rounded(.up)
        let whole = CGRect(x: -overlap, y: end, width: map + 2 * overlap, height: map - 2 * end)
        var composer: Composer?
        do {
            for row in 0..<3 {
                for column in 0..<3 {
                    let place = CGRect(x: Double(column) * side, y: Double(row) * side, width: side, height: side)
                    let drawn = place.insetBy(dx: -overlap, dy: -overlap).intersection(whole)
                    let rect = MercatorRect(west: drawn.minX / perRadian - .pi, east: drawn.maxX / perRadian - .pi,
                                            south: .pi - drawn.maxY / perRadian, north: .pi - drawn.minY / perRadian)
                    let snapshot = try await GlobeSnapshotter.draw(rect, size: drawn.size, dark: dark)
                    let tile = Tile(place: place, drawn: snapshot.rect, image: snapshot.image)
                    if composer == nil {
                        let pixels = Int(GlobeCloseUp.worldPixels(scale: Double(tile.image.width) / (tile.drawn.width * perRadian)).rounded())
                        composer = Composer(side: pixels)
                    }
                    guard let current = composer else { return nil }
                    await current.draw(tile)
                }
            }
        } catch {
            return nil
        }
        guard let image = await composer?.finish() else { return nil }
        Task.detached(priority: .utility) { write(image, to: url) }
        return image
    }

    /// Downsampled world texture for offscreen snapshots (e.g., shareable recap card) to avoid a 140 MB GPU upload.
    @MainActor
    static func loadThumbnail(dark: Bool, maxPixelSize: Int) async -> CGImage? {
        let url = cacheURL(dark: dark)
        if let thumbnail = await readThumbnail(url, maxPixelSize: maxPixelSize) { return thumbnail }
        return await load(dark: dark)
    }

    /// One snapshot, the part of the map it is there for (in points, from the north-west corner) and what it shows.
    private struct Tile: @unchecked Sendable {
        let place: CGRect
        let drawn: MercatorRect
        let image: CGImage
    }

    /// Composites the 9 MapKit tiles sequentially into one square bitmap off the main thread.
    private final class Composer: @unchecked Sendable {
        private let side: Int
        private let scale: Double
        private let output: CGContext
        private var top = 0.0
        private var bottom = 0.0

        init?(side: Int) {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let output = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                         space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            output.interpolationQuality = .high
            self.side = side
            self.scale = Double(side) / GlobeCloseUp.worldMapWidth
            self.output = output
        }

        @concurrent
        func draw(_ tile: Tile) async {
            let map = GlobeCloseUp.worldMapWidth, perRadian = map / (2 * .pi)
            func area(_ rect: CGRect) -> CGRect {
                CGRect(x: rect.minX * scale, y: (map - rect.maxY) * scale, width: rect.width * scale, height: rect.height * scale)
            }
            let drawn = CGRect(x: (tile.drawn.west + .pi) * perRadian, y: (.pi - tile.drawn.north) * perRadian,
                               width: tile.drawn.width * perRadian, height: tile.drawn.height * perRadian)
            output.saveGState()
            output.clip(to: area(tile.place).integral)
            output.draw(tile.image, in: area(drawn))
            output.restoreGState()
            if tile.place.minY == 0 { top = max(top, drawn.minY) }
            if tile.place.maxY == map { bottom = max(bottom, map - drawn.maxY) }
        }

        @concurrent
        func finish() async -> CGImage? {
            // MapKit stops a few rows short of both ends of the map: they take the colour of the nearest one, and so do
            // the poles past them.
            if let data = output.data {
                let row = output.bytesPerRow
                let first = Int((top * scale).rounded(.up)) + 1
                let last = side - 2 - Int((bottom * scale).rounded(.up))
                for y in 0..<first { memcpy(data + y * row, data + first * row, row) }
                for y in (last + 1)..<side { memcpy(data + y * row, data + last * row, row) }
            }
            return output.makeImage()
        }
    }

    @MainActor
    private static func cacheURL(dark: Bool) -> URL {
        let system = ProcessInfo.processInfo.operatingSystemVersionString
            .filter { $0.isLetter || $0.isNumber || $0 == "." }
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Orbite", isDirectory: true)
        // A new macOS can restyle Plans: one cache per system build. And one per display scale: a Retina display
        // gets twice the pixels.
        let scale = Int(NSScreen.main?.backingScaleFactor ?? 1)
        return folder.appendingPathComponent("globe-\(dark ? "dark" : "light")-\(system)-\(scale)x-v\(version).heic")
    }

    @concurrent
    private static func read(_ url: URL) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        // Left undecoded (2 MB instead of 70): Metal's texture loader decodes it once, off the main thread.
        let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
        return image.flatMap { $0.width == $0.height ? $0 : nil }
    }

    @concurrent
    private static func readThumbnail(_ url: URL, maxPixelSize: Int) async -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: false,
        ]
        let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        return image.flatMap { $0.width == $0.height ? $0 : nil }
    }

    private static func write(_ image: CGImage, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        CGImageDestinationFinalize(destination)
    }
}

/// MapKit's snapshots of the Plan, all in the same style: the world texture and the pieces laid over it must match.
enum GlobeSnapshotter {
    /// `rect` drawn at `size` points, at the main display's scale, and what the image really shows.
    static func draw(_ rect: MercatorRect, size: CGSize, dark: Bool) async throws -> (image: CGImage, rect: MercatorRect) {
        let world = MKMapRect.world.width, turn = 2 * Double.pi
        let options = MKMapSnapshotter.Options()
        options.mapRect = MKMapRect(x: (rect.west / turn + 0.5) * world, y: (0.5 - rect.north / turn) * world,
                                    width: rect.width / turn * world, height: rect.height / turn * world)
        options.size = size
        let configuration = MKStandardMapConfiguration(elevationStyle: .flat, emphasisStyle: .default)
        configuration.pointOfInterestFilter = .excludingAll
        configuration.showsTraffic = false
        options.preferredConfiguration = configuration
        options.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let snapshot = try await MKMapSnapshotter(options: options).start()
        guard let image = await Drawn(image: snapshot.image).pixels() else { throw CocoaError(.fileReadCorruptFile) }

        // MapKit says where two places of the map landed (its points count from the bottom): no guessing its edges.
        func point(_ share: Double) -> (x: Double, y: Double, at: CGPoint) {
            let x = rect.west + rect.width * share, y = rect.south + rect.height * share
            let longitude = (x - (x / turn).rounded() * turn) * 180 / .pi
            return (x, y, snapshot.point(for: CLLocationCoordinate2D(latitude: MercatorRect.latitude(y: y), longitude: longitude)))
        }
        let a = point(0.25), b = point(0.75)
        let perX = (b.at.x - a.at.x) / (b.x - a.x), perY = (b.at.y - a.at.y) / (b.y - a.y)
        guard perX > 0, perY > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let west = a.x - a.at.x / perX, south = a.y - a.at.y / perY
        return (image, MercatorRect(west: west, east: west + size.width / perX, south: south, north: south + size.height / perY))
    }

    /// Copying the pixels out of a snapshot takes most of a frame: not on the main thread, the globe may be moving.
    private nonisolated struct Drawn: @unchecked Sendable {
        let image: NSImage

        @concurrent
        func pixels() async -> CGImage? {
            var frame = CGRect(origin: .zero, size: image.size)
            return image.cgImage(forProposedRect: &frame, context: nil, hints: nil)
        }
    }
}
