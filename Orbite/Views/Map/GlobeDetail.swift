import AppKit
import Metal
import QuartzCore

/// Keeps the globe sharp when it is zoomed. The world texture holds one scale of the map and blurs past it: MapKit
/// draws the part in view again at the scale it shows at, and the shader lays that patch over the texture, where
/// it fades in. While the globe moves, a patch is asked for only when nothing there does; once it stops, for the
/// very view. The last ones stay a while for the way back. Offline, MapKit fails: the world texture shows.
final class GlobeDetail {
    struct Patch {
        let piece: GlobePiece
        /// Where MapKit drew it.
        let rect: MercatorRect
        let texture: MTLTexture
        /// 0…1, on its way to 1 when `shown`, to 0 otherwise.
        fileprivate(set) var opacity = 0.0
        fileprivate(set) var shown = true
    }

    /// As many as the shader takes.
    static let maxPatches = 4
    /// Seconds a patch takes to fade in or out.
    private static let fade = 0.25

    /// Oldest first, the order they are laid in.
    private(set) var patches: [Patch] = []
    /// A new patch is there to be drawn.
    var onLoad: () -> Void = {}

    private let queue: MTLCommandQueue
    private var dark = false
    private var scale: CGFloat = 1
    /// Bounds the area of a patch, in square points: 40 MB on the GPU, 105 on a Retina display.
    private var maxPoints: Double { min(8e6, 20e6 / Double(scale * scale)) }
    private var view: GlobeCloseUp?
    /// Where the globe is flying to, while it does. Nil for a view the world texture is enough for.
    private var landing: GlobeCloseUp?
    private var flying = false
    private var loading: [GlobePiece] = []
    private var moving = false
    private var rest: Task<Void, Never>?
    /// Failures in a row (offline, usually), and the wait before the next try.
    private var failures = 0
    private var retry: Task<Void, Never>?
    /// Counts the changes of appearance: what was asked for before one is thrown away.
    private var generation = 0
    private var lastFrame: CFTimeInterval = 0

    init(queue: MTLCommandQueue) {
        self.queue = queue
    }

    /// Called with the camera of every frame. `scale`: pixels to the point.
    func follow(_ camera: GlobeCamera, landing destination: GlobeCamera?, size: CGSize, shift: CGFloat, scale: CGFloat,
                dark: Bool) {
        if dark != self.dark || scale != self.scale {
            self.dark = dark
            self.scale = scale
            clear()
        }
        let view = GlobeCloseUp(camera: camera, size: size, shift: shift, scale: scale)
        let landing = destination.flatMap { GlobeCloseUp(camera: $0, size: size, shift: shift, scale: scale) }
        guard view != self.view || landing != self.landing || flying != (destination != nil) else { return }
        self.view = view
        self.landing = landing
        flying = destination != nil
        choose()
        moving = true
        rest?.cancel()
        rest = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            self?.moving = false
            self?.load()
            // Left alone, the globe needs no more than what shows.
            try? await Task.sleep(for: .seconds(12))
            guard !Task.isCancelled else { return }
            self?.trim()
        }
        load()
    }

    /// Moves the fades on to `time`. True until they are over.
    func advance(to time: CFTimeInterval) -> Bool {
        let step = min(1.0 / 30, max(0, time - lastFrame)) / Self.fade
        lastFrame = time
        var fading = false
        for index in patches.indices {
            let patch = patches[index]
            let opacity = patch.shown ? min(1, patch.opacity + step) : max(0, patch.opacity - step)
            patches[index].opacity = opacity
            if opacity != (patch.shown ? 1 : 0) { fading = true }
        }
        // Release faded-out GPU textures promptly instead of holding up to 160 MB while invisible.
        if view == nil && !fading && !patches.isEmpty {
            patches.removeAll()
        } else if patches.count > 2 {
            var hiddenCount = 0
            patches.removeAll { patch in
                guard !patch.shown && patch.opacity == 0 else { return false }
                hiddenCount += 1
                // Keep at most one invisible fallback patch while zoomed in.
                return hiddenCount > 1
            }
        }
        return fading
    }

    /// Forgets every patch, loaded or on its way.
    func clear() {
        generation += 1
        patches = []
        loading = []
        view = nil
        landing = nil
        flying = false
        failures = 0
        retry?.cancel()
        retry = nil
        rest?.cancel()
    }

    // MARK: Choosing

    /// Shows the patch that suits the view best and hides the newer ones lying over it. While none does, what is
    /// there stays until one is loaded.
    private func choose() {
        guard let view else {
            // Seen from afar: the world texture does.
            for index in patches.indices { patches[index].shown = false }
            return
        }
        if let best = best(for: view, moving: false) ?? best(for: view, moving: true) {
            for index in best..<patches.count { patches[index].shown = index == best }
        } else {
            // From much further than it was drawn for, a patch is a stamp of labels too small to read.
            for index in patches.indices where patches[index].piece.mapWidth > 5 * view.mapWidth { patches[index].shown = false }
        }
    }

    /// The newest patch that suits `view`.
    private func best(for view: GlobeCloseUp, moving: Bool) -> Int? {
        let wanted = view.piece(maxPoints: maxPoints)
        return patches.lastIndex { $0.piece.suits(view, wanted: wanted, moving: moving) }
    }

    // MARK: Loading

    /// Asks MapKit for what the view misses, if anything. During a flight, only for what it will miss on landing.
    private func load() {
        guard let view = flying ? landing : view, retry == nil else { return }
        let moving = moving && !flying
        let piece = view.piece(maxPoints: maxPoints)
        // One at a time while the globe moves. Once it stops, what it needs does not wait for an old request.
        guard best(for: view, moving: moving) == nil,
              !loading.contains(where: { $0.suits(view, wanted: piece, moving: moving) }),
              loading.count < (moving ? 1 : 2) else { return }
        loading.append(piece)
        let generation = generation, dark = dark, queue = queue
        Task { [weak self] in
            var patch: Patch?
            if let drawn = try? await GlobeSnapshotter.draw(piece.rect, size: piece.size, dark: dark),
               let texture = await Self.upload(drawn.image, to: queue) {
                patch = Patch(piece: piece, rect: drawn.rect, texture: texture)
            }
            self?.loaded(patch, for: piece, generation: generation)
        }
    }

    private func loaded(_ patch: Patch?, for piece: GlobePiece, generation: Int) {
        guard generation == self.generation else { return }
        loading.removeAll { $0 == piece }
        if let patch {
            failures = 0
            add(patch)
            // The globe may have moved on meanwhile.
            load()
        } else if retry == nil {
            // After 2 s, 4 s… up to 20 s: back online, the map sharpens by itself.
            failures += 1
            let wait = min(20, exp2(Double(failures)))
            retry = Task { [weak self] in
                try? await Task.sleep(for: .seconds(wait))
                guard !Task.isCancelled else { return }
                self?.retry = nil
                self?.load()
            }
        }
    }

    private func add(_ patch: Patch) {
        // Too late, the globe is elsewhere, or there is better already.
        let useful = [view, landing].compactMap(\.self).contains { view in
            best(for: view, moving: false) == nil && patch.piece.mapWidth < 2.5 * view.mapWidth
                && patch.rect.intersects(view.visible.turned(towards: patch.rect))
        }
        guard useful else { return }
        patches.append(patch)
        choose()
        // The oldest make room.
        while patches.count > Self.maxPatches || (patches.count > 2 && bytes > 160_000_000) { patches.removeFirst() }
        onLoad()
    }

    /// What the patches take on the GPU, mipmaps included.
    private var bytes: Int { patches.reduce(0) { $0 + $1.texture.width * $1.texture.height * 16 / 3 } }

    /// Keeps only the patch on show, if it covers the view.
    private func trim() {
        guard let view else {
            patches = []
            return
        }
        if let best = best(for: view, moving: false) { patches = [patches[best]] }
    }

    /// The image as a texture, in the world texture's colours, with its mipmaps.
    @concurrent
    private nonisolated static func upload(_ image: CGImage, to queue: MTLCommandQueue) async -> MTLTexture? {
        let width = image.width, height = image.height, rowBytes = width * 4
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: true)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .private
        // Core Graphics draws straight into the buffer the GPU copies from.
        guard let buffer = queue.device.makeBuffer(length: rowBytes * height, options: .storageModeShared),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: buffer.contents(), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: rowBytes, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let texture = queue.device.makeTexture(descriptor: descriptor),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeBlitCommandEncoder() else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        encoder.copy(from: buffer, sourceOffset: 0, sourceBytesPerRow: rowBytes, sourceBytesPerImage: rowBytes * height,
                     sourceSize: MTLSize(width: width, height: height, depth: 1),
                     to: texture, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        encoder.generateMipmaps(for: texture)
        encoder.endEncoding()
        // Frames go through the same queue: they wait for the copy by themselves.
        commands.commit()
        return texture
    }
}
