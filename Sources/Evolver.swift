import Foundation
import simd

/// Slowly evolving artistic state. Each style has a *current* configuration that
/// glides toward a *target*; targets are re-rolled over time (Haze / Rothko: every
/// 35–80 s, glacially) and — when the music is driving — on 32-kick phrases.
/// Everything is interpolated — including noise seeds — so nothing ever pops.
final class Evolver {
    // Rothko: (split1, split2, third, gap), (marginX, marginY, roughness, seed)
    var rothko = SIMD4<Float>(0.55, 0.30, 0, 0.03)
    var rothko2 = SIMD4<Float>(0.12, 0.08, 0.025, 0)
    private var rothkoT = SIMD4<Float>(0.55, 0.30, 0, 0.03)
    private var rothko2T = SIMD4<Float>(0.12, 0.08, 0.025, 0)

    // Haze: (blobCount, rMin, rMax, warp), (halftone, streaks, scratches, seed),
    //       (gradient, accent, misregistration, grain)
    var haze = SIMD4<Float>(6, 0.15, 0.4, 0.3)
    var haze2 = SIMD4<Float>(0, 0, 0, 0)
    var haze3 = SIMD4<Float>(0, 0.3, 0.6, 1)
    private var hazeT = SIMD4<Float>(6, 0.15, 0.4, 0.3)
    private var haze2T = SIMD4<Float>(0, 0, 0, 0)
    private var haze3T = SIMD4<Float>(0, 0.3, 0.6, 1)

    /// Linear RGB. 0–3: Rothko ground/top/middle/bottom. 4–7: Haze ink ramp
    /// (ground, halo, core, accent).
    var palette = [SIMD3<Float>](repeating: .zero, count: 8)
    private var paletteT = [SIMD3<Float>](repeating: .zero, count: 8)

    private var slowTimer: Float = 40
    private var lastEnergy: Float = 0
    private var rothkoPaletteIndex = -1
    private var hazePaletteIndex = -1

    init() {
        newRothko(centroid: 0.35)
        newHaze(centroid: 0.4, drive: 0)
        snapToTargets()
    }

    private var lastHazePhraseBeat = 0

    func update(dt: Float, f: AudioAnalyzer.Features, drive: Float, forceEvolve: Bool) {
        // Ambient styles: re-compose every so often; big shifts in loudness hurry it along.
        let energyShift = abs(f.energySlow - lastEnergy)
        lastEnergy = f.energySlow
        slowTimer -= dt * (1 + min(4, energyShift * 400))
        if slowTimer <= 0 || forceEvolve {
            newRothko(centroid: f.centroid)
            newHaze(centroid: f.centroid, drive: drive)
            slowTimer = .random(in: 35...80)
        }
        // Driving Haze re-prints on 32-kick phrases.
        if drive > 0.5 && f.beatCount - lastHazePhraseBeat >= 32 {
            lastHazePhraseBeat = f.beatCount
            newHaze(centroid: f.centroid, drive: drive)
        }

        let kSlow = 1 - expf(-dt / 12)      // composition: very slow
        let kSlowC = 1 - expf(-dt / 16)     // color: slower still
        rothko += (rothkoT - rothko) * kSlow
        rothko2 += (rothko2T - rothko2) * kSlow
        let kHaze = 1 - expf(-dt / (12 - 9 * drive))   // glacial when ambient, quick when driving
        haze += (hazeT - haze) * kHaze
        haze2 += (haze2T - haze2) * kHaze
        haze3 += (haze3T - haze3) * kHaze
        for i in 0..<4 { palette[i] += (paletteT[i] - palette[i]) * kSlowC }
        let kHazeC = 1 - expf(-dt / (16 - 12 * drive))
        for i in 4..<8 { palette[i] += (paletteT[i] - palette[i]) * kHazeC }
    }

    /// For the app icon: a clean, simple Haze print in a chosen ink — no halftone,
    /// streaks or scratches, which turn to mush at small icon sizes.
    func prepareIcon(palette index: Int, seed: Float) {
        hazeT = SIMD4(5, 0.17, 0.42, 0.35)
        haze2T = SIMD4(0, 0, 0, seed)
        haze3T = SIMD4(0, 0.25, 0.5, 0.9)
        let p = Self.hazePalettes[index % Self.hazePalettes.count]
        for i in 0..<4 { paletteT[4 + i] = linear(p.colors[i]) }
        snapToTargets()
    }

    func snapToTargets() {
        rothko = rothkoT; rothko2 = rothko2T
        haze = hazeT; haze2 = haze2T; haze3 = haze3T
        palette = paletteT
    }

    // MARK: Target generation

    private func chance(_ p: Float) -> Bool { Float.random(in: 0...1) < p }

    private func newHaze(centroid: Float, drive: Float) {
        hazeT = SIMD4(.random(in: 3...9), .random(in: 0.12...0.24), .random(in: 0.3...0.62), .random(in: 0.15...0.6))
        haze2T = SIMD4(chance(0.3 + 0.4 * drive) ? .random(in: 0.45...0.85) : 0,   // halftone screen
                       chance(0.25 + 0.25 * drive) ? .random(in: 0.4...1.0) : 0,   // vertical dash streaks
                       chance(0.3) ? .random(in: 0.5...1.0) : 0,       // scratch lines
                       haze2T.w + .random(in: 0.8...2.0))              // composition seed
        haze3T = SIMD4(chance(0.35) ? .random(in: 0.5...1.0) : 0,      // vertical gradient
                       .random(in: 0...0.6),                           // accent glow
                       .random(in: 0.3...1.0),                         // misregistration
                       .random(in: 0.7...1.2))                         // paper grain

        // brighter music → brighter inks; driving music → the punchier, more saturated inks
        let weights = Self.hazePalettes.map {
            max(0.1, 1 - abs($0.brightness - centroid) * 1.4) * (1 + 2.5 * drive * $0.punch)
        }
        var idx = weightedPick(weights)
        if idx == hazePaletteIndex { idx = (idx + 1) % Self.hazePalettes.count }
        hazePaletteIndex = idx
        for i in 0..<4 { paletteT[4 + i] = linear(Self.hazePalettes[idx].colors[i]) }
    }

    private func newRothko(centroid: Float) {
        let my = Float.random(in: 0.06...0.11)
        let split1 = Float.random(in: 0.44...0.68)
        let third: Float = chance(0.45) ? 1 : 0
        let split2 = Float.random(in: (my + 0.17)...max(my + 0.18, split1 - 0.15))
        rothkoT = SIMD4(split1, split2, third, .random(in: 0.015...0.05))
        rothko2T = SIMD4(.random(in: 0.08...0.22), my, .random(in: 0.015...0.04),
                         rothko2T.w + .random(in: 0.6...1.8))

        let weights = Self.rothkoPalettes.map { max(0.08, 1 - abs($0.brightness - centroid) * 1.6) }
        var idx = weightedPick(weights)
        if idx == rothkoPaletteIndex { idx = (idx + 1) % Self.rothkoPalettes.count }
        rothkoPaletteIndex = idx
        let p = Self.rothkoPalettes[idx]
        var fields = [p.colors[1], p.colors[2], p.colors[3]]
        if Bool.random() { fields.swapAt(0, 1) }
        paletteT[0] = linear(p.colors[0])
        for i in 0..<3 { paletteT[i + 1] = linear(fields[i]) }
    }

    private func weightedPick(_ w: [Float]) -> Int {
        let total = w.reduce(0, +)
        var r = Float.random(in: 0..<total)
        for (i, x) in w.enumerated() {
            r -= x
            if r < 0 { return i }
        }
        return w.count - 1
    }

    private func linear(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(powf(c.x, 2.2), powf(c.y, 2.2), powf(c.z, 2.2))
    }

    // MARK: Palettes (sRGB)

    struct Palette {
        let brightness: Float
        let colors: [SIMD3<Float>]
        var punch: Float = 0.5
    }

    /// Haze ink ramps: ground → halo → core, plus an accent. Drawn from the reference prints:
    /// washed-out riso / screen-print inks, never true black.
    static let hazePalettes: [Palette] = [
        // orange ground, sage-teal halos, cobalt cores
        .init(brightness: 0.55, colors: [[0.86, 0.58, 0.40], [0.47, 0.68, 0.64], [0.16, 0.32, 0.78], [0.95, 0.72, 0.50]], punch: 0.6),
        // cobalt wash with pale-blue light
        .init(brightness: 0.4, colors: [[0.14, 0.33, 0.78], [0.32, 0.55, 0.90], [0.82, 0.86, 0.93], [0.08, 0.16, 0.42]], punch: 0.7),
        // dusk: lavender, deep violet, rose, moss green
        .init(brightness: 0.35, colors: [[0.47, 0.50, 0.74], [0.27, 0.24, 0.42], [0.80, 0.56, 0.56], [0.48, 0.67, 0.44]], punch: 0.2),
        // ochre with a cream bloom
        .init(brightness: 0.6, colors: [[0.72, 0.50, 0.26], [0.80, 0.66, 0.46], [0.94, 0.88, 0.76], [0.46, 0.42, 0.40]], punch: 0.1),
        // fluoro pink with charcoal and amber
        .init(brightness: 0.65, colors: [[0.86, 0.38, 0.46], [0.93, 0.66, 0.72], [0.32, 0.29, 0.34], [0.96, 0.66, 0.26]], punch: 1.0),
        // teal with bottle green and mustard
        .init(brightness: 0.5, colors: [[0.42, 0.76, 0.80], [0.20, 0.38, 0.32], [0.70, 0.86, 0.88], [0.86, 0.76, 0.36]], punch: 0.6),
        // magenta, chartreuse, red
        .init(brightness: 0.7, colors: [[0.76, 0.42, 0.63], [0.82, 0.84, 0.48], [0.94, 0.72, 0.82], [0.88, 0.28, 0.16]], punch: 1.0),
        // mint paper with teal and a deep plum core
        .init(brightness: 0.85, colors: [[0.94, 0.96, 0.93], [0.50, 0.78, 0.74], [0.26, 0.22, 0.28], [0.72, 0.90, 0.86]], punch: 0.3),
    ]

    static let rothkoPalettes: [Palette] = [
        .init(brightness: 0.35, colors: [[0.13, 0.17, 0.32], [0.66, 0.27, 0.14], [0.22, 0.30, 0.52], [0.10, 0.11, 0.20]]),
        .init(brightness: 0.85, colors: [[0.78, 0.32, 0.12], [0.96, 0.64, 0.20], [0.86, 0.18, 0.10], [0.98, 0.82, 0.38]]),
        .init(brightness: 0.15, colors: [[0.26, 0.05, 0.06], [0.48, 0.11, 0.08], [0.13, 0.03, 0.04], [0.58, 0.20, 0.10]]),
        .init(brightness: 0.75, colors: [[0.80, 0.46, 0.30], [0.95, 0.88, 0.74], [0.56, 0.16, 0.30], [0.90, 0.62, 0.22]]),
        .init(brightness: 0.05, colors: [[0.11, 0.08, 0.13], [0.34, 0.15, 0.27], [0.19, 0.15, 0.26], [0.38, 0.21, 0.27]]),
        .init(brightness: 0.5, colors: [[0.10, 0.30, 0.30], [0.22, 0.56, 0.46], [0.08, 0.17, 0.29], [0.62, 0.70, 0.42]]),
        .init(brightness: 0.6, colors: [[0.46, 0.10, 0.30], [0.86, 0.36, 0.36], [0.30, 0.08, 0.36], [0.95, 0.66, 0.42]]),
        .init(brightness: 0.45, colors: [[0.62, 0.40, 0.12], [0.10, 0.08, 0.07], [0.82, 0.58, 0.18], [0.36, 0.14, 0.08]]),
    ]
}
