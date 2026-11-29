import Foundation
import Metal
import MetalKit
import QuartzCore

/// Must match `struct Uniforms` in Shaders.metal (all float4 → no padding surprises).
struct Uniforms {
    var resolution = SIMD4<Float>(repeating: 0) // w, h, 1/w, 1/h of the scene texture
    var time = SIMD4<Float>(repeating: 0)       // t, dt, flow, -
    var weights = SIMD4<Float>(repeating: 0)    // rothko, haze, -, -
    var bandsA = SIMD4<Float>(repeating: 0)     // bass, lowMid, mid, high
    var bandsB = SIMD4<Float>(repeating: 0)     // air, level, flux, beat
    var tempo = SIMD4<Float>(repeating: 0)      // beatPhase, bpm, vibe, energySlow
    var rothko = SIMD4<Float>(repeating: 0)
    var rothko2 = SIMD4<Float>(repeating: 0)
    var haze = SIMD4<Float>(repeating: 0)
    var haze2 = SIMD4<Float>(repeating: 0)
    var haze3 = SIMD4<Float>(repeating: 0)
    var misc = SIMD4<Float>(repeating: 0)       // reset, centroid, output w, output h
    var hazeDyn = SIMD4<Float>(repeating: 0)    // drive, haze clock, kick jitter seed, -
    var pal0 = SIMD4<Float>(repeating: 0)       // Rothko ground, top, middle, bottom
    var pal1 = SIMD4<Float>(repeating: 0)
    var pal2 = SIMD4<Float>(repeating: 0)
    var pal3 = SIMD4<Float>(repeating: 0)
    var hz0 = SIMD4<Float>(repeating: 0)        // Haze ink ramp
    var hz1 = SIMD4<Float>(repeating: 0)
    var hz2 = SIMD4<Float>(repeating: 0)
    var hz3 = SIMD4<Float>(repeating: 0)
    var haze4 = SIMD4<Float>(repeating: 0)      // stretch, flow, cells, contour
    var haze5 = SIMD4<Float>(repeating: 0)      // ink dots, spray, -, dot size
}

enum Style: Int, CaseIterable {
    case rothko = 0, haze = 1
    var name: String {
        switch self {
        case .rothko: return "Rothko"
        case .haze: return "Haze"
        }
    }
}

@MainActor
final class Renderer: NSObject, MTKViewDelegate {
    enum RendererError: Error, CustomStringConvertible {
        case missingShaders, noQueue, compile(String)
        var description: String {
            switch self {
            case .missingShaders: return "Shaders.metal not found in app bundle"
            case .noQueue: return "Could not create Metal command queue"
            case .compile(let s): return "Shader compile error: \(s)"
            }
        }
    }

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let scenePSO: MTLRenderPipelineState
    private let postPSO: MTLRenderPipelineState
    private var sceneTex: [MTLTexture] = []
    private var cur = 0
    private var needsReset = true

    let analyzer: AudioAnalyzer?
    weak var model: VizModel?
    let evolver = Evolver()

    var renderScale: Float = 0.65
    /// For snapshots / benchmarks: pins the style blend instead of following the mode / music.
    var forcedWeights: SIMD2<Float>?

    private var uniforms = Uniforms()
    private var time: Float = 0
    private var flow: Float = 0
    private var hazeTime: Float = 0
    /// How "driving" Haze looks: follows the music's vibe, smoothed.
    private var hazeDrive: Float = 0
    /// Linear crossfade state per style (sums to 1); eased before upload.
    private var weights = SIMD2<Float>(0, 1)
    private var lastTime = CACurrentMediaTime()
    private var lastStats: CFTimeInterval = 0
    private var lastLog: CFTimeInterval = 0
    private let debugLog = ProcessInfo.processInfo.environment["RESONANCE_DEBUG"] != nil


    init(device: MTLDevice, outputFormat: MTLPixelFormat, analyzer: AudioAnalyzer?, model: VizModel?) throws {
        self.device = device
        self.analyzer = analyzer
        self.model = model
        guard let q = device.makeCommandQueue() else { throw RendererError.noQueue }
        queue = q

        guard let url = Bundle.main.url(forResource: "Shaders", withExtension: "metal"),
              let source = try? String(contentsOf: url, encoding: .utf8) else {
            throw RendererError.missingShaders
        }
        let library: MTLLibrary
        do {
            let opts = MTLCompileOptions()
            if #available(macOS 15.0, *) { opts.mathMode = .fast }
            library = try device.makeLibrary(source: source, options: opts)
        } catch {
            throw RendererError.compile("\(error)")
        }

        func pipeline(_ fragment: String, _ format: MTLPixelFormat) throws -> MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: "fullscreenVertex")
            d.fragmentFunction = library.makeFunction(name: fragment)
            d.colorAttachments[0].pixelFormat = format
            return try device.makeRenderPipelineState(descriptor: d)
        }
        scenePSO = try pipeline("sceneFragment", .rgba16Float)
        postPSO = try pipeline("postFragment", outputFormat)
        super.init()
        if let model { renderScale = model.quality.renderScale }
    }

    var dominantStyle: Style {
        weights.x > weights.y ? .rothko : .haze
    }

    // MARK: MTKViewDelegate

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = Float(min(0.1, max(0.0001, now - lastTime)))
        lastTime = now

        if let model { renderScale = model.quality.renderScale }
        analyzer?.update(dt: dt)
        let f = analyzer?.features ?? AudioAnalyzer.Features()
        let evolve = model?.evolveRequested ?? false
        model?.evolveRequested = false
        advance(dt: dt, features: f, forceEvolve: evolve)

        guard let pass = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let cb = queue.makeCommandBuffer() else { return }
        encode(cb, outputPass: pass, outputSize: view.drawableSize)
        cb.present(drawable)
        cb.commit()

        if now - lastStats > 0.25 {
            lastStats = now
            model?.updateStats(style: dominantStyle.name, bpm: f.bpm, vibe: f.vibe, silent: f.silent)
            if debugLog, now - lastLog > 1 {
                lastLog = now
                print(String(format: "level %.2f bass %.2f vibe %.2f bpm %5.1f per %.2f on %.2f reg %.2f kicks %d style %@ silent %d",
                             f.level, f.bass, f.vibe, f.bpm, f.periodicity, analyzer?.onsetStrength ?? 0,
                             f.kickRegularity, f.beatCount, dominantStyle.name, f.silent ? 1 : 0))
                fflush(stdout)
            }
        }
    }

    // MARK: Simulation

    func advance(dt: Float, features f: AudioAnalyzer.Features, forceEvolve: Bool = false) {
        time += dt

        let eased: SIMD2<Float>
        if let forcedWeights {
            weights = forcedWeights
            eased = forcedWeights
        } else {
            let style: Style
            switch model?.mode ?? .haze {
            case .rothko: style = .rothko
            case .haze: style = .haze      // Haze itself morphs from ambient to driving with the vibe
            }
            var target = SIMD2<Float>(repeating: 0)
            target[style.rawValue] = 1
            let step = dt / 3.5   // crossfade takes ~3.5 s
            for i in 0..<2 {
                weights[i] += max(-step, min(step, target[i] - weights[i]))
            }
            var e = weights * weights * (3 - 2 * weights)
            e /= max(1e-4, e.x + e.y)
            eased = e
        }

        // "Flow time": the visuals' internal clock runs faster when the music is louder.
        flow += dt * (0.35 + 1.1 * f.level)

        // Haze morphs with the music instead of handing off to another style.
        if forcedWeights != nil { hazeDrive = f.vibe }
        else { hazeDrive += (f.vibe - hazeDrive) * (1 - expf(-dt / 2)) }
        hazeTime += dt * (0.35 + 1.1 * f.level) * 0.35 * (1 + 1.5 * hazeDrive)

        evolver.update(dt: dt, f: f, drive: hazeDrive, forceEvolve: forceEvolve)

        var u = uniforms
        u.time = SIMD4(time, dt, flow, 0)
        u.weights = SIMD4(eased.x, eased.y, 0, 0)
        u.bandsA = SIMD4(f.bass, f.lowMid, f.mid, f.high)
        u.bandsB = SIMD4(f.air, f.level, f.flux, f.beat)
        u.tempo = SIMD4(f.beatPhase, f.bpm, f.vibe, f.energySlow)
        u.rothko = evolver.rothko
        u.rothko2 = evolver.rothko2
        u.haze = evolver.haze
        u.haze2 = evolver.haze2
        u.haze3 = evolver.haze3
        u.misc.y = f.centroid
        u.hazeDyn = SIMD4(hazeDrive, hazeTime, Float(f.beatCount % 97), 0)
        let p = evolver.palette
        u.pal0 = SIMD4(p[0], 1); u.pal1 = SIMD4(p[1], 1); u.pal2 = SIMD4(p[2], 1); u.pal3 = SIMD4(p[3], 1)
        u.hz0 = SIMD4(p[4], 1); u.hz1 = SIMD4(p[5], 1); u.hz2 = SIMD4(p[6], 1); u.hz3 = SIMD4(p[7], 1)
        u.haze4 = evolver.haze4
        u.haze5 = evolver.haze5
        uniforms = u
    }

    // MARK: Encoding

    private func ensureTextures(width: Int, height: Int) {
        if let t = sceneTex.first, t.width == width, t.height == height { return }
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float,
                                                         width: width, height: height, mipmapped: true)
        d.usage = [.renderTarget, .shaderRead]
        d.storageMode = .private
        sceneTex = [device.makeTexture(descriptor: d)!, device.makeTexture(descriptor: d)!]
        needsReset = true
    }

    func encode(_ cb: MTLCommandBuffer, outputPass: MTLRenderPassDescriptor, outputSize: CGSize) {
        let w = max(16, Int(Float(outputSize.width) * renderScale))
        let h = max(16, Int(Float(outputSize.height) * renderScale))
        ensureTextures(width: w, height: h)
        let src = sceneTex[cur], dst = sceneTex[1 - cur]

        var u = uniforms
        u.resolution = SIMD4(Float(w), Float(h), 1 / Float(w), 1 / Float(h))
        u.misc.x = needsReset ? 1 : 0
        u.misc.z = Float(outputSize.width)
        u.misc.w = Float(outputSize.height)
        needsReset = false
        let size = MemoryLayout<Uniforms>.stride

        let sp = MTLRenderPassDescriptor()
        sp.colorAttachments[0].texture = dst
        sp.colorAttachments[0].loadAction = .dontCare
        sp.colorAttachments[0].storeAction = .store
        if let enc = cb.makeRenderCommandEncoder(descriptor: sp) {
            enc.setRenderPipelineState(scenePSO)
            enc.setFragmentBytes(&u, length: size, index: 0)
            enc.setFragmentTexture(src, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }
        if let blit = cb.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: dst)
            blit.endEncoding()
        }
        if let enc = cb.makeRenderCommandEncoder(descriptor: outputPass) {
            enc.setRenderPipelineState(postPSO)
            enc.setFragmentBytes(&u, length: size, index: 0)
            enc.setFragmentTexture(dst, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }
        cur = 1 - cur
    }

    /// Renders one frame offscreen and returns BGRA8 pixels (used by --snapshot / --bench).
    @discardableResult
    func renderOffscreen(width: Int, height: Int, format: MTLPixelFormat = .bgra8Unorm_srgb, readBack: Bool = true) -> [UInt8]? {
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        d.usage = [.renderTarget]
        d.storageMode = .private
        guard let target = device.makeTexture(descriptor: d),
              let buffer = device.makeBuffer(length: width * height * 4, options: .storageModeShared),
              let cb = queue.makeCommandBuffer() else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        encode(cb, outputPass: pass, outputSize: CGSize(width: width, height: height))
        if readBack, let blit = cb.makeBlitCommandEncoder() {
            blit.copy(from: target, sourceSlice: 0, sourceLevel: 0,
                      sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                      sourceSize: MTLSize(width: width, height: height, depth: 1),
                      to: buffer, destinationOffset: 0,
                      destinationBytesPerRow: width * 4, destinationBytesPerImage: width * height * 4)
            blit.endEncoding()
        }
        cb.commit()
        cb.waitUntilCompleted()
        guard readBack else { return nil }
        let ptr = buffer.contents().assumingMemoryBound(to: UInt8.self)
        return Array(UnsafeBufferPointer(start: ptr, count: width * height * 4))
    }
}
