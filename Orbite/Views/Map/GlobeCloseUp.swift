import CoreGraphics
import Foundation

/// A rectangle of the Mercator map the Plan is drawn on, in radians: x is the longitude, running past ±π
/// across the date line; y goes from -π at 85.05° S to π at 85.05° N.
nonisolated struct MercatorRect: Equatable, Sendable {
    /// How far from the equator MapKit draws: 85°. Asked for more, it shifts the whole image.
    static let end = atanh(sin(85 * Double.pi / 180))

    var west: Double
    var east: Double
    var south: Double
    var north: Double

    var width: Double { east - west }
    var height: Double { north - south }

    func contains(_ other: MercatorRect) -> Bool {
        west <= other.west && other.east <= east && south <= other.south && other.north <= north
    }

    func intersects(_ other: MercatorRect) -> Bool {
        west < other.east && other.west < east && south < other.north && other.south < north
    }

    /// The same places, whole turns away: as near as can be to `other`.
    func turned(towards other: MercatorRect) -> MercatorRect {
        let turns = ((other.west + other.east - west - east) / (4 * .pi)).rounded() * 2 * .pi
        return MercatorRect(west: west + turns, east: east + turns, south: south, north: north)
    }

    /// Height on the map of a latitude, from its sine, a hair short of `end`: pieces cut on whole points cover it.
    static func y(sine: Double) -> Double { min(end - 0.006, max(0.006 - end, atanh(min(0.999, max(-0.999, sine))))) }

    /// Latitude at a height on the map, in degrees.
    static func latitude(y: Double) -> Double { atan(sinh(y)) * 180 / .pi }
}

/// What the globe shows of the Plan once it is too close for the world texture (GlobeTexture), which blurs when
/// it is magnified: the part of the map in view, and the scale it shows at.
nonisolated struct GlobeCloseUp: Equatable, Sendable {
    /// Width of the whole map in the world texture, in points: the scale MapKit chose its labels for.
    static let worldMapWidth = 4200.0

    /// Width of the world texture, in pixels, on a display of `scale` pixels to the point: as sharp as MapKit draws,
    /// up to 105 MB on the GPU.
    static func worldPixels(scale: Double) -> Double { min(5120, worldMapWidth * scale) }

    /// The part of the map in view, short of the rim, where the map is too foreshortened to read.
    let visible: MercatorRect
    /// Width of the whole map, in points, that puts its labels on the globe at their own size.
    let mapWidth: Double

    /// Nil as long as the world texture is sharp enough on a display of `scale` pixels to the point.
    /// `shift`: see GlobeProjection.
    init?(camera: GlobeCamera, size: CGSize, shift: CGFloat = 0, scale: Double) {
        guard size.width > 0, size.height > 0, camera.radius > 0 else { return nil }
        let latitude = camera.latitude * .pi / 180, longitude = camera.longitude * .pi / 180
        let sinLat = sin(latitude), cosLat = cos(latitude)
        // The edges of the view, from the globe's centre, in Earth radii.
        let left = Double(-size.width / 2 - shift) / camera.radius, right = Double(size.width / 2 - shift) / camera.radius
        let top = Double(size.height / 2) / camera.radius

        // The extremes lie on the outline of the view, or on the rim where the view goes past it.
        var rect = MercatorRect(west: .infinity, east: -.infinity, south: .infinity, north: -.infinity)
        func include(_ x: Double, _ y: Double) {
            let reach = (x * x + y * y).squareRoot(), rim = 0.985
            let k = reach > rim ? rim / reach : 1
            let x = x * k, y = y * k, z = (1 - x * x - y * y).squareRoot()
            let east = atan2(x, cosLat * z - sinLat * y)
            let height = MercatorRect.y(sine: cosLat * y + sinLat * z)
            rect.west = min(rect.west, east)
            rect.east = max(rect.east, east)
            rect.south = min(rect.south, height)
            rect.north = max(rect.north, height)
        }
        let steps = 32
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            include(left + (right - left) * t, top)
            include(left + (right - left) * t, -top)
            include(left, top * (1 - 2 * t))
            include(right, top * (1 - 2 * t))
        }
        // Around a pole every longitude shows.
        if left < 0, right > 0, cosLat < top {
            rect.west = -.pi
            rect.east = .pi
            if sinLat > 0 { rect.north = MercatorRect.y(sine: 1) } else { rect.south = MercatorRect.y(sine: -1) }
        }
        // MapKit draws at most half of the map at once (see `piece`): what lies further round the pole, seen at
        // a slant, keeps the world texture.
        rect.west = max(rect.west, -1.3)
        rect.east = min(rect.east, 1.3)
        if rect.height > 3 {
            if sinLat >= 0 { rect.north = rect.south + 3 } else { rect.south = rect.north - 3 }
        }

        // Mercator stretches with the latitude: labels at their own size in the middle of the view would blur
        // towards the equator, where the map is magnified most. Take a finer map then, within reason.
        let nearest = rect.south < 0 && rect.north > 0 ? 0 : min(abs(rect.south), abs(rect.north))
        mapWidth = 2 * .pi * camera.radius * max(cosLat, min(0.78 / cosh(nearest), 1.5 * cosLat))
        guard mapWidth * scale > Self.worldPixels(scale: scale) else { return nil }
        rect.west += longitude
        rect.east += longitude
        visible = rect
    }

    /// The piece of the map to lay over the globe: what is in view with some room around it, so that small moves
    /// find it there already, at the nearest scale step. `maxPoints` bounds its area, in square points.
    func piece(maxPoints: Double) -> GlobePiece {
        // Never coarser than the world texture: MapKit would name fewer countries than from further away.
        var step = max(0, Int((2 * log2(0.9 * mapWidth / 4096) - 0.5).rounded(.up)))
        var margin = 0.2
        while true {
            let piece = GlobePiece(around: visible, margin: margin, step: step)
            if Double(piece.size.width * piece.size.height) <= maxPoints || step < -4 { return piece }
            // Too large for the GPU's memory: less room around it first, then a coarser map.
            if margin > 0.06 { margin /= 2 } else { (margin, step) = (0.1, step - 1) }
        }
    }
}

/// A piece of the Plan as MapKit is asked to draw it.
nonisolated struct GlobePiece: Equatable, Sendable {
    let rect: MercatorRect
    /// Size of the image, in points.
    let size: CGSize
    /// The scales go by steps of √2: pieces next to each other are drawn alike, so one takes over from the other unnoticed.
    let step: Int

    /// Width of the whole map at this scale, in points. Never one of MapKit's own zoom levels (256 · 2ⁿ), where two
    /// pieces can disagree on their labels.
    var mapWidth: Double { Self.mapWidth(step: step) }

    static func mapWidth(step: Int) -> Double { 4096 * exp2((Double(step) + 0.5) / 2) }

    /// `margin`: room on each side, as a share of `visible`.
    init(around visible: MercatorRect, margin: Double, step: Int) {
        let mapWidth = Self.mapWidth(step: step), perRadian = mapWidth / (2 * .pi)
        // MapKit refuses to draw more than half of the map's width, or 53 % of its height, in one image.
        let width = min(visible.width * (1 + 2 * margin), 3.12), height = min(visible.height * (1 + 2 * margin), 3.3)
        let middle = (x: (visible.west + visible.east) / 2, y: (visible.south + visible.north) / 2)
        let north = min(MercatorRect.end, max(middle.y + height / 2, visible.north))
        let south = max(-MercatorRect.end, min(north - height, visible.south))
        // On whole points of the map: two pieces of the same scale put the same pixels in the same places.
        let left = ((middle.x - width / 2 + .pi) * perRadian).rounded(.down)
        let right = ((middle.x + width / 2 + .pi) * perRadian).rounded(.up)
        let top = max(((.pi - north) * perRadian).rounded(.down), ((.pi - MercatorRect.end) * perRadian).rounded(.up))
        let bottom = min(((.pi - south) * perRadian).rounded(.up), ((.pi + MercatorRect.end) * perRadian).rounded(.down))
        self.step = step
        size = CGSize(width: right - left, height: bottom - top)
        rect = MercatorRect(west: left / perRadian - .pi, east: right / perRadian - .pi,
                            south: .pi - bottom / perRadian, north: .pi - top / perRadian)
    }

    /// Whether the piece does for what is in view: all of it, at about the right scale. While the globe moves,
    /// about is enough. `wanted` is the piece that would be asked for.
    func suits(_ view: GlobeCloseUp, wanted: GlobePiece, moving: Bool) -> Bool {
        if self == wanted { return true }
        guard rect.contains(view.visible.turned(towards: rect)) else { return false }
        let scale = mapWidth / view.mapWidth
        return step == wanted.step || (moving ? 0.5...2.5 : 0.8...1.45).contains(scale)
    }
}
