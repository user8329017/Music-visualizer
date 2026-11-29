import Foundation
import Metal
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// `Resonance --selftest`: feeds synthetic music through the analyzer and prints what it hears.
enum SelfTest {
    static func run() {
        let sr = 48_000.0
        let cases: [(String, (Int) -> Float)] = [
            ("techno 128", { techno($0, sr, bpm: 128) }),
            ("house 122 (no hats)", { techno($0, sr, bpm: 122, hats: false) }),
            ("ambient pads", { ambient($0, sr) }),
            ("ambient + soft pulse", { ambient($0, sr) + 0.15 * softPulse($0, sr) }),
            ("rain / noise texture", { noise($0) * 0.05 }),
            ("single held tone", { Float(sin(2 * .pi * 220 * Double($0) / sr)) * 0.1 }),
            ("techno heavy bassline", { techno($0, sr, bpm: 132) + 0.35 * Float(sin(2 * .pi * 48 * Double($0) / sr)) }),
            ("tape-loop ambient", tapeLoopAmbient(sr)),
            ("dub techno", dubTechno(sr)),
            ("silence", { _ in 0 }),
        ]
        for (name, gen) in cases {
            let ring = SampleRing(capacity: 1 << 15)
            let an = AudioAnalyzer(ring: ring)
            an.sampleRate = sr
            let block = 480
            var buf = [Float](repeating: 0, count: block)
            var i = 0
            var line = "\(name.padding(toLength: 22, withPad: " ", startingAt: 0))"
            for step in 0..<(Int(sr) * 24 / block) {
                for k in 0..<block { buf[k] = gen(i + k) }
                i += block
                buf.withUnsafeBufferPointer { ring.write($0.baseAddress!, count: block) }
                an.update(dt: 0.01)
                if (step + 1) % (Int(sr) * 6 / block) == 0 {
                    let f = an.features
                    line += String(format: " | %2ds vibe %.2f bpm %5.1f per %.2f on %.2f reg %.2f",
                                   (step + 1) * block / Int(sr), f.vibe, f.bpm, f.periodicity, an.onsetStrength, f.kickRegularity)
                }
            }
            print(line)
        }
    }

    static func noise(_ i: Int) -> Float {
        var x = UInt32(truncatingIfNeeded: i &* 747796405 &+ 2891336453)
        x = ((x >> ((x >> 28) &+ 4)) ^ x) &* 277803737
        x = (x >> 22) ^ x
        return Float(x) / Float(UInt32.max) * 2 - 1
    }

    static func techno(_ i: Int, _ sr: Double, bpm: Double, hats: Bool = true) -> Float {
        let t = Double(i) / sr
        let beat = 60 / bpm
        let tb = t.truncatingRemainder(dividingBy: beat)
        let kick = sin(2 * .pi * (45 * tb + 3 * (1 - exp(-30 * tb)))) * exp(-tb * 7)
        let th = (t + beat / 2).truncatingRemainder(dividingBy: beat)
        let hat = hats ? Double(noise(i)) * exp(-th * 45) * 0.25 : 0
        let bass = sin(2 * .pi * 55 * t) * 0.12 * (0.5 + 0.5 * sin(2 * .pi * t / (beat * 4)))
        let pad = sin(2 * .pi * 220 * t) * 0.05 + sin(2 * .pi * 330 * t) * 0.04
        return Float(kick * 0.8 + hat + bass + pad)
    }

    static func ambient(_ i: Int, _ sr: Double) -> Float {
        let t = Double(i) / sr
        let freqs: [Double] = [110, 164.8, 220.5, 277.2, 329.6, 440.8]
        var s = 0.0
        for (k, f) in freqs.enumerated() {
            let lfo = 0.5 + 0.5 * sin(2 * .pi * t / (7 + Double(k) * 2.3) + Double(k))
            s += sin(2 * .pi * f * t + 0.3 * sin(2 * .pi * 0.2 * t)) * lfo * 0.08
        }
        return Float(s) + noise(i) * 0.01
    }

    final class Filter { var a: Float = 0; var b: Float = 0 }

    /// Basinski-style: a degrading tape loop — sustained chords, a looped swell, deep rumble,
    /// hiss and random dropout crackles. Should read as ambient.
    static func tapeLoopAmbient(_ sr: Double) -> (Int) -> Float {
        let st = Filter()
        return { i in
            let t = Double(i) / sr
            let loop = 0.55 + 0.45 * sin(2 * .pi * t / 6.3)                 // the loop's swell
            let flutter = 1 + 0.004 * sin(2 * .pi * 5.7 * t)                  // tape wow/flutter
            var pad = 0.0
            for (k, f) in [98.0, 146.8, 196.0, 246.9, 293.7].enumerated() {
                pad += sin(2 * .pi * f * flutter * t + Double(k)) * 0.07
            }
            st.a += (noise(i) - st.a) * 0.004                                 // deep rumble
            st.b += (noise(i &+ 77) - st.b) * 0.3                             // hiss
            let crackle: Float = noise(i / 2400 &* 31) > 0.93 ? noise(i) * 0.25 : 0   // dropouts
            return Float(pad * loop) + st.a * 1.2 + st.b * 0.04 + crackle
        }
    }

    /// Dub techno: soft deep kick, washy offbeat chord stabs with long tails, rumble. Should read as driving.
    static func dubTechno(_ sr: Double) -> (Int) -> Float {
        let st = Filter()
        return { i in
            let t = Double(i) / sr
            let beat = 60.0 / 120
            let tb = t.truncatingRemainder(dividingBy: beat)
            let kick = sin(2 * .pi * (42 * tb + 1.5 * (1 - exp(-25 * tb)))) * exp(-tb * 5) * 0.45
            let to = (t + beat / 2).truncatingRemainder(dividingBy: beat)
            let chordEnv = exp(-to * 2.5)
            var chord = 0.0
            for f in [220.0, 261.6, 329.6, 392.0] { chord += sin(2 * .pi * f * t) }
            st.a += (noise(i) - st.a) * 0.01
            return Float(kick + chord * chordEnv * 0.04) + st.a * 0.5 + noise(i) * 0.01
        }
    }

    /// A gentle swell every ~3.7 s — ambient music often has slow pulses that shouldn't read as "techno".
    static func softPulse(_ i: Int, _ sr: Double) -> Float {
        let t = Double(i) / sr
        let p = t.truncatingRemainder(dividingBy: 3.7)
        return Float(sin(2 * .pi * 60 * t) * exp(-p * 1.5))
    }
}

/// `Resonance --snapshot <dir>`: renders a few stills of each style with synthetic audio.
enum Snapshot {
    @MainActor
    static func run(outDir: String) {
        let w = 1280, h = 800
        guard let device = MTLCreateSystemDefaultDevice() else { print("No Metal device"); return }
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)

        let shots: [(name: String, w: SIMD2<Float>, techno: Bool, seconds: Float)] = [
            ("haze_a", [0, 1], false, 4), ("haze_b", [0, 1], false, 4),
            ("haze_c", [0, 1], false, 4), ("haze_d", [0, 1], false, 4),
            ("haze_drive_a", [0, 1], true, 4), ("haze_drive_b", [0, 1], true, 4),
            ("haze_drive_c", [0, 1], true, 4),
            ("rothko_a", [1, 0], false, 4), ("rothko_b", [1, 0], true, 4),
            ("crossfade", [0.5, 0.5], false, 3),
        ]
        for shot in shots {
            do {
                let r = try Renderer(device: device, outputFormat: .bgra8Unorm_srgb, analyzer: nil, model: nil)
                r.renderScale = 1
                r.forcedWeights = shot.w
                r.advance(dt: 0.016, features: synthetic(t: 0, techno: shot.techno), forceEvolve: true)
                r.evolver.snapToTargets()
                let frames = Int(shot.seconds * 60)
                var pixels: [UInt8]?
                for fi in 0..<frames {
                    r.advance(dt: 1 / 60, features: synthetic(t: Float(fi) / 60, techno: shot.techno))
                    if fi == frames - 1 {
                        pixels = r.renderOffscreen(width: w, height: h)
                    } else if fi % 3 == 0 || fi > frames - 30 {
                        r.renderOffscreen(width: w / 2, height: h / 2, readBack: false)
                    }
                }
                if let pixels {
                    let path = (outDir as NSString).appendingPathComponent(shot.name + ".png")
                    writePNG(pixels, w, h, path)
                    print("wrote \(path)")
                }
            } catch {
                print("snapshot failed: \(error)")
                return
            }
        }
    }

    /// `Resonance --bench`: GPU time per frame for each style at full-screen Retina sizes.
    @MainActor
    static func bench() {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        print("GPU: \(device.name)")
        let (w, h) = (3024, 1964)
        let cases: [(String, SIMD2<Float>)] = [("haze", [0, 1]), ("rothko", [1, 0]), ("crossfade", [0.5, 0.5])]
        for (name, weights) in cases {
            var line = name.padding(toLength: 10, withPad: " ", startingAt: 0)
            for q in Quality.allCases {
                guard let r = try? Renderer(device: device, outputFormat: .bgra8Unorm_srgb, analyzer: nil, model: nil) else { return }
                r.renderScale = q.renderScale
                r.forcedWeights = weights
                for i in 0..<5 { r.advance(dt: 1 / 60, features: synthetic(t: Float(i) / 60, techno: true)); r.renderOffscreen(width: w, height: h, readBack: false) }
                let n = 40
                let t0 = CFAbsoluteTimeGetCurrent()
                for i in 0..<n {
                    r.advance(dt: 1 / 60, features: synthetic(t: Float(i) / 60, techno: true))
                    r.renderOffscreen(width: w, height: h, readBack: false)
                }
                let ms = (CFAbsoluteTimeGetCurrent() - t0) / Double(n) * 1000
                line += String(format: "  %@ %5.1f ms", q.label, ms)
            }
            print(line)
        }
    }

    static func synthetic(t: Float, techno: Bool) -> AudioAnalyzer.Features {
        var f = AudioAnalyzer.Features()
        f.silent = false
        if techno {
            let bp = 60 / Float(128)
            let ph = fmodf(t, bp) / bp
            f.beat = expf(-ph * bp * 5.5)
            f.bass = 0.3 + 0.7 * f.beat
            f.lowMid = 0.4; f.mid = 0.5 + 0.2 * sinf(t * 3)
            f.high = 0.5 + 0.4 * expf(-fmodf(ph + 0.5, 1) * 6)
            f.air = 0.4; f.level = 0.7; f.flux = 0.5 * f.beat
            f.bpm = 128; f.beatPhase = ph; f.vibe = 0.85; f.energySlow = 0.7; f.centroid = 0.55
        } else {
            f.bass = 0.3 + 0.15 * sinf(t * 0.7)
            f.lowMid = 0.45; f.mid = 0.35 + 0.1 * sinf(t * 0.4)
            f.high = 0.15; f.air = 0.1; f.level = 0.4; f.flux = 0.05
            f.vibe = 0.1; f.energySlow = 0.4; f.centroid = 0.35
        }
        return f
    }

    static func makeImage(_ bgra: [UInt8], _ w: Int, _ h: Int) -> CGImage? {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        guard let provider = CGDataProvider(data: Data(bgra) as CFData) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                       space: cs, bitmapInfo: info, provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    static func save(_ img: CGImage, _ path: String) {
        guard let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                         UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
    }

    static func writePNG(_ bgra: [UInt8], _ w: Int, _ h: Int, _ path: String) {
        if let img = makeImage(bgra, w, h) { save(img, path) }
    }

    /// `Resonance --icon <dir> [picks]`: renders Haze prints as 1024×1024 macOS app icons,
    /// shaped to Apple's icon grid (824 pt rounded-square body, transparent margin, soft shadow).
    /// `picks` like "0:3,4:7" renders only palette:seed pairs.
    @MainActor
    static func icons(outDir: String, only: String?) {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        var jobs: [(Int, Int)] = []
        if let only {
            for part in only.split(separator: ",") {
                let ab = part.split(separator: ":").compactMap { Int($0) }
                if ab.count == 2 { jobs.append((ab[0], ab[1])) }
            }
        } else {
            for p in 0..<Evolver.hazePalettes.count { for s in 0..<2 { jobs.append((p, s)) } }
        }
        let size = 1024, body = 824
        for (palette, seed) in jobs {
            guard let r = try? Renderer(device: device, outputFormat: .bgra8Unorm_srgb, analyzer: nil, model: nil) else { return }
            r.renderScale = 1
            r.forcedWeights = [0, 1]
            r.evolver.prepareIcon(palette: palette, seed: Float(seed) * 2.37 + 0.6)
            // let the print settle (feedback + slow drift) before capturing
            var pixels: [UInt8]?
            for fi in 0..<150 {
                var f = synthetic(t: Float(fi) / 60, techno: false)
                f.bass = 0.3
                r.advance(dt: 1 / 60, features: f)
                if fi == 149 { pixels = r.renderOffscreen(width: body, height: body) }
                else if fi % 3 == 0 { r.renderOffscreen(width: body, height: body, readBack: false) }
            }
            guard let pixels, let art = makeImage(pixels, body, body),
                  let icon = iconImage(art, size: size, body: body) else { continue }
            let path = (outDir as NSString).appendingPathComponent("icon_p\(palette)_s\(seed).png")
            save(icon, path)
            print("wrote \(path)")
        }
    }

    /// `Resonance --gallery <dir> [drive]`: one still per Haze recipe (palette + composition +
    /// print texture), for checking new looks against the reference images.
    @MainActor
    static func gallery(outDir: String, driving: Bool, big: Bool = false) {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        try? FileManager.default.createDirectory(atPath: outDir, withIntermediateDirectories: true)
        // name, palette, compose (stretch, flow, cells, contour), print (dots, spray, -, dot size), halftone
        let recipes: [(String, Int, SIMD4<Float>, SIMD4<Float>, Float)] = [
            ("p08_flow_spray", 8, [0, 1, 0, 0], [0, 1, 0, 0], 0),
            ("p09_dots", 9, [0, 0, 0, 0], [1, 0, 0, 0.5], 0),
            ("p11_dots", 11, [0, 0, 0, 0], [0.9, 0, 0, 0.2], 0),
            ("p12_dots_spray", 12, [0.6, 0, 0, 0], [0.9, 0.7, 0, 0], 0),
            ("p00_cells", 0, [0, 0, 1, 0], [0, 0.3, 0, 0], 0),
            ("p15_flow_contour", 15, [0, 1, 0, 1], [0, 0, 0, 0], 0),
            ("p10_stretch", 10, [1, 0, 0, 0], [0, 0, 0, 0], 0),
            ("p17_stretch", 17, [0.8, 0, 0, 0], [0, 0, 0, 0], 0),
            ("p21_blobs", 21, [0, 0, 0, 0], [0, 0.4, 0, 0], 0),
            ("p20_stretch", 20, [0.7, 0, 0, 0], [0, 0, 0, 0], 0),
            ("p23_spray", 23, [0.5, 0, 0, 0], [0, 1, 0, 0], 0),
            ("p24_stretch_spray", 24, [1, 0, 0, 0], [0, 0.8, 0, 0], 0),
            ("p19_cells", 19, [0, 0, 1, 0], [0, 0, 0, 0], 0.6),
            ("p18_stretch", 18, [0.9, 0, 0, 0], [0, 0, 0, 0], 0.5),
            ("p14_flow", 14, [0, 1, 0, 0], [0, 0.5, 0, 0], 0),
            ("p16_cells_contour", 16, [0, 0, 1, 0.8], [0, 0, 0, 0], 0),
        ]
        let (w, h) = big ? (1920, 1200) : (640, 400)
        for (name, palette, compose, prnt, halftone) in recipes {
            guard let r = try? Renderer(device: device, outputFormat: .bgra8Unorm_srgb, analyzer: nil, model: nil) else { return }
            r.renderScale = 1
            r.forcedWeights = [0, 1]
            r.evolver.prepareRecipe(palette: palette, seed: Float(palette) * 1.37 + 0.6, compose: compose,
                                    print: prnt, halftone: halftone)
            var pixels: [UInt8]?
            for fi in 0..<180 {
                r.advance(dt: 1 / 60, features: synthetic(t: Float(fi) / 60, techno: driving))
                if fi == 179 { pixels = r.renderOffscreen(width: w, height: h) }
                else if fi % 3 == 0 { r.renderOffscreen(width: w, height: h, readBack: false) }
            }
            guard let pixels else { continue }
            let path = (outDir as NSString).appendingPathComponent(name + ".png")
            writePNG(pixels, w, h, path)
            print("wrote \(path)")
        }
    }

    /// Superellipse — close to Apple's continuous-corner icon shape.
    static func squircle(_ r: CGRect, n: CGFloat = 5) -> CGPath {
        let path = CGMutablePath()
        let steps = 720
        for i in 0...steps {
            let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
            let c = cos(t), s = sin(t)
            let x = r.midX + pow(abs(c), 2 / n) * (c < 0 ? -1 : 1) * r.width / 2
            let y = r.midY + pow(abs(s), 2 / n) * (s < 0 ? -1 : 1) * r.height / 2
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        path.closeSubpath()
        return path
    }

    static func iconImage(_ art: CGImage, size: Int, body: Int) -> CGImage? {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let inset = CGFloat(size - body) / 2
        let rect = CGRect(x: inset, y: inset, width: CGFloat(body), height: CGFloat(body))
        let shape = squircle(rect)
        // soft drop shadow, as on standard macOS icons
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 22, color: CGColor(gray: 0, alpha: 0.32))
        ctx.addPath(shape)
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fillPath()
        ctx.restoreGState()
        // the print itself
        ctx.saveGState()
        ctx.addPath(shape)
        ctx.clip()
        ctx.interpolationQuality = .high
        ctx.draw(art, in: rect)
        // faint light from above, like a sheet under a lamp
        let grad = CGGradient(colorsSpace: cs, colors: [CGColor(gray: 1, alpha: 0.10), CGColor(gray: 1, alpha: 0)] as CFArray,
                              locations: [0, 1])!
        ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.midY), options: [])
        ctx.restoreGState()
        // hairline edge so light prints don't dissolve into a light Dock
        ctx.addPath(shape)
        ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.12))
        ctx.setLineWidth(2)
        ctx.strokePath()
        return ctx.makeImage()
    }
}
