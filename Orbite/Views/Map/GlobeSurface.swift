import AppKit
import MetalKit
import SwiftUI

/// Mirrors GlobeUniforms in Globe.metal, field for field.
private struct GlobeUniforms {
    var glow: SIMD4<Float>
    var ocean: SIMD4<Float>
    var sun: SIMD4<Float>
    var night: SIMD4<Float>
    var outBasis: SIMD4<Float>
    var eastBasis: SIMD4<Float>
    var northBasis: SIMD4<Float>
    var center: SIMD2<Float>
    var drawableSize: SIMD2<Float>
    var radius: Float
    var longitude: Float
    var hasTexture: Float
    var patchCount: Float
}

/// Mirrors GlobePatch in Globe.metal.
private struct GlobePatchUniforms {
    var corner = SIMD2<Float>.zero
    var size = SIMD2<Float>.one
    var opacity: Float = 0
}

/// The Earth itself, drawn by Metal: a sphere wearing the Plan map, sharper pieces of it up close, and its
/// atmosphere. Draws only when the camera or the map changes, in the same Core Animation transaction as the
/// SwiftUI places over it: the globe and its pins move in the same frame.
struct GlobeSurface: NSViewRepresentable {
    let camera: GlobeCamera
    /// Where the globe is flying to: the sharp map of that place loads on the way.
    var landing: GlobeCamera? = nil
    let texture: CGImage?
    let dark: Bool
    /// Unit vector towards the light, Earth-fixed: the sun, or a fixed light from the upper left.
    let light: SIMD3<Double>
    /// Night falls where the light does not reach; off, the whole globe keeps the Plan's colours.
    let dayNight: Bool
    /// Points from the middle of the view to the globe's centre, along x.
    var shift: CGFloat = 0

    func makeCoordinator() -> GlobeRenderer { GlobeRenderer() }

    func makeNSView(context: Context) -> MTKView { context.coordinator.makeView() }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator.update(view, camera: camera, landing: landing, texture: texture, dark: dark, light: light,
                                   dayNight: dayNight, shift: shift)
    }

    static func dismantleNSView(_ view: MTKView, coordinator: GlobeRenderer) { coordinator.stop() }
}

/// Lets the mouse through to SwiftUI, which turns the globe and handles the clicks on the places.
private final class GlobeMetalView: MTKView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class GlobeRenderer: NSObject, MTKViewDelegate {
    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private lazy var pipeline: MTLRenderPipelineState? = device.flatMap { Self.makePipeline(device: $0) }
    private var texture: MTLTexture?
    private var textureSource: CGImage?
    private lazy var detail: GlobeDetail? = queue.map { GlobeDetail(queue: $0) }
    /// Draws the frames of a fade while the globe is still. When it moves, its own frames carry the fade along:
    /// two for one refresh would wait for each other.
    private var fades: CADisplayLink?
    private weak var faded: MTKView?
    private var movedAt: CFTimeInterval = 0
    private var camera = GlobeCamera(latitude: 0, longitude: 0, radius: 100)
    private var landing: GlobeCamera?
    private var dark = false
    private var light = SIMD3<Double>(1, 0, 0)
    private var dayNight = false
    private var shift: CGFloat = 0

    func makeView() -> MTKView {
        let view = GlobeMetalView(frame: .zero, device: device)
        view.delegate = self
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        // The map texture holds sRGB values: show them as they are.
        (view.layer as? CAMetalLayer)?.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        // Presented with the transaction SwiftUI commits, not whenever the GPU is done.
        (view.layer as? CAMetalLayer)?.presentsWithTransaction = true
        detail?.onLoad = { [weak view] in view?.needsDisplay = true }
        return view
    }

    func stop() {
        fades?.invalidate()
        fades = nil
        detail?.clear()
        texture = nil
        textureSource = nil
    }

    func update(_ view: MTKView, camera: GlobeCamera, landing: GlobeCamera?, texture source: CGImage?, dark: Bool,
                light: SIMD3<Double>, dayNight: Bool, shift: CGFloat) {
        if source !== textureSource {
            textureSource = source
            if let source { upload(source, to: view) }
        }
        guard camera != self.camera || landing != self.landing || dark != self.dark || light != self.light
            || dayNight != self.dayNight || shift != self.shift else { return }
        self.camera = camera
        self.landing = landing
        self.dark = dark
        self.light = light
        self.dayNight = dayNight
        self.shift = shift
        movedAt = CACurrentMediaTime()
        // Now, inside SwiftUI's update, where the places take their new positions: not at the next display pass.
        view.draw()
    }

    /// The loader decodes the image and builds the mipmaps off the main thread; the old texture stays meanwhile.
    private func upload(_ image: CGImage, to view: MTKView) {
        guard let device else { return }
        let loader = MTKTextureLoader(device: device)
        Task { [weak self, weak view] in
            let texture = try? await loader.newTexture(cgImage: image, options: [
                .SRGB: false,
                .allocateMipmaps: true,
                .generateMipmaps: true,
                .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                .textureStorageMode: MTLStorageMode.private.rawValue,
            ])
            guard let self, let texture, self.textureSource === image else { return }
            self.texture = texture
            view?.needsDisplay = true
        }
    }

    /// Draws the globe into `encoder`, in a drawable of `size` pixels, `scale` of them to the point.
    fileprivate static func encode(_ encoder: MTLRenderCommandEncoder, pipeline: MTLRenderPipelineState,
                                   camera: GlobeCamera, size: CGSize, scale: Float, texture: MTLTexture?,
                                   patches: [GlobeDetail.Patch] = [], dark: Bool, light: SIMD3<Double>, dayNight: Bool,
                                   shift: Float = 0) {
        guard size.width > 0, size.height > 0 else { return }
        let latitude = camera.latitude * .pi / 180
        let longitude = camera.longitude * .pi / 180
        let sinLat = Float(sin(latitude)), cosLat = Float(cos(latitude))
        let sinLon = Float(sin(longitude)), cosLon = Float(cos(longitude))
        let patches = patches.filter { $0.opacity > 0 }.suffix(GlobeDetail.maxPatches)
        var uniforms = GlobeUniforms(
            glow: dark ? SIMD4(0.36, 0.62, 1.0, 0.55) : SIMD4(0.50, 0.74, 1.0, 0.65),
            ocean: dark ? SIMD4(0.11, 0.17, 0.30, 1) : SIMD4(0.55, 0.76, 0.95, 1),
            sun: SIMD4(Float(light.x), Float(light.y), Float(light.z), 0),
            // The dark map is already dim: its night side keeps more. Alpha 0: no night at all.
            night: dark ? SIMD4(0.30, 0.34, 0.50, dayNight ? 1 : 0) : SIMD4(0.20, 0.24, 0.38, dayNight ? 1 : 0),
            outBasis: SIMD4(cosLat * cosLon, cosLat * sinLon, sinLat, sinLat),
            eastBasis: SIMD4(-sinLon, cosLon, 0, cosLat),
            northBasis: SIMD4(-sinLat * cosLon, -sinLat * sinLon, cosLat, 0),
            center: SIMD2(Float(size.width) / 2 + shift * scale, Float(size.height) / 2),
            drawableSize: SIMD2(Float(size.width), Float(size.height)),
            radius: Float(camera.radius) * scale,
            longitude: Float(longitude),
            hasTexture: texture == nil ? 0 : 1,
            patchCount: Float(patches.count))
        var pieces = [GlobePatchUniforms](repeating: GlobePatchUniforms(), count: GlobeDetail.maxPatches)
        for (index, patch) in patches.enumerated() {
            // From the middle of the view, worked out in double precision: single would shake the map up close.
            pieces[index] = GlobePatchUniforms(corner: SIMD2(Float(patch.rect.west - longitude), Float(patch.rect.north)),
                                               size: SIMD2(Float(patch.rect.width), Float(patch.rect.height)),
                                               opacity: Float(patch.opacity))
            encoder.setFragmentTexture(patch.texture, index: 1 + index)
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<GlobeUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<GlobeUniforms>.stride, index: 0)
        encoder.setFragmentBytes(&pieces, length: MemoryLayout<GlobePatchUniforms>.stride * pieces.count, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    fileprivate static func makePipeline(device: MTLDevice) -> MTLRenderPipelineState? {
        guard let library = device.makeDefaultLibrary() else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "globeVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "globeFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        view.needsDisplay = true
    }

    func draw(in view: MTKView) {
        guard let pipeline, let queue, let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable, view.bounds.width > 0,
              let commands = queue.makeCommandBuffer(),
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        let scale = view.drawableSize.width / view.bounds.width
        detail?.follow(camera, landing: landing, size: view.bounds.size, shift: shift, scale: scale, dark: dark)
        let fading = detail?.advance(to: CACurrentMediaTime()) ?? false
        Self.encode(encoder, pipeline: pipeline, camera: camera, size: view.drawableSize, scale: Float(scale),
                    texture: texture, patches: detail?.patches ?? [], dark: dark, light: light, dayNight: dayNight,
                    shift: Float(shift))
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilScheduled()
        drawable.present()

        if !fading {
            fades?.invalidate()
            fades = nil
        } else if fades == nil {
            let link = view.displayLink(target: self, selector: #selector(drawFade(_:)))
            link.add(to: .main, forMode: .common)
            fades = link
            faded = view
        }
    }

    @objc private func drawFade(_ link: CADisplayLink) {
        if CACurrentMediaTime() - movedAt > 1.5 * link.duration { faded?.draw() }
    }
}

/// The globe drawn once into an image, off screen, for the recap's shareable card.
enum GlobeSnapshot {
    /// A single small pass: waiting for it here is shorter than a hop through a continuation.
    private static func finish(_ commands: MTLCommandBuffer) {
        commands.commit()
        commands.waitUntilCompleted()
    }

    static func render(camera: GlobeCamera, size: CGSize, scale: CGFloat, texture image: CGImage?,
                       patches: [GlobeDetail.Patch] = [], dark: Bool, light: SIMD3<Double>,
                       dayNight: Bool) async -> CGImage? {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let pipeline = GlobeRenderer.makePipeline(device: device) else { return nil }
        var texture: MTLTexture?
        if let image {
            texture = try? await MTKTextureLoader(device: device).newTexture(cgImage: image, options: [
                .SRGB: false,
                .allocateMipmaps: true,
                .generateMipmaps: true,
                .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                .textureStorageMode: MTLStorageMode.private.rawValue,
            ])
        }
        let width = Int(size.width * scale), height = Int(size.height * scale)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: width, height: height,
                                                                  mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .shared
        guard let target = device.makeTexture(descriptor: descriptor), let commands = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return nil }
        GlobeRenderer.encode(encoder, pipeline: pipeline, camera: camera, size: CGSize(width: width, height: height),
                             scale: Float(scale), texture: texture, patches: patches, dark: dark, light: light,
                             dayNight: dayNight)
        encoder.endEncoding()
        finish(commands)

        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let data = context.data else { return nil }
        target.getBytes(data, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return context.makeImage()
    }
}
