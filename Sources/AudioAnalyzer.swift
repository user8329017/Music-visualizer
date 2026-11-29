import Foundation
import Accelerate

/// Turns raw samples into musical features at a fixed hop rate (~94 Hz at 48 kHz):
/// band energies, spectral flux, kick detection, tempo, and a "vibe" score that
/// runs from 0 (ambient / beatless) to 1 (driving / four-on-the-floor).
final class AudioAnalyzer {
    struct Features {
        var level: Float = 0        // overall loudness (normalized)
        var bass: Float = 0         // 20–150 Hz
        var lowMid: Float = 0       // 150–500 Hz
        var mid: Float = 0          // 500–2 kHz
        var high: Float = 0         // 2–6 kHz
        var air: Float = 0          // 6–16 kHz
        var flux: Float = 0         // spectral change (normalized)
        var beat: Float = 0         // 1 on a detected kick, decays
        var beatCount = 0           // total kicks detected
        var centroid: Float = 0.3   // spectral brightness 0..1
        var bpm: Float = 0
        var beatPhase: Float = 0    // 0..1 position within the beat
        var periodicity: Float = 0  // how rhythmically regular the onsets are
        var beatRate: Float = 0     // kicks per second (last 8 s)
        var kickRegularity: Float = 0 // 0..1: do the kicks land on a steady grid?
        var vibe: Float = 0         // 0 ambient … 1 driving
        var energySlow: Float = 0   // loudness, slow (≈3 s)
        var silent = true
    }

    let ring: SampleRing
    var sampleRate: Double = 48_000
    private(set) var features = Features()

    let n = 2048
    let hop = 512
    private let log2n: vDSP_Length = 11
    private let fftSetup: FFTSetup

    private let window: UnsafeMutablePointer<Float>
    private let frame: UnsafeMutablePointer<Float>
    private let windowed: UnsafeMutablePointer<Float>
    private let real: UnsafeMutablePointer<Float>
    private let imag: UnsafeMutablePointer<Float>
    private let mag: UnsafeMutablePointer<Float>

    private var processed = 0

    // Normalization (automatic gain) state
    private var bandPeak = [Float](repeating: 1e-4, count: 5)
    private var bandSmooth = [Float](repeating: 0, count: 5)
    private var levelPeak: Float = 1e-4
    private var levelSmooth: Float = 0
    private var fluxPeak: Float = 1e-4
    private var fluxSmooth: Float = 0
    private var centroidSmooth: Float = 0.3
    private var silenceTime: Float = 10

    // Onset bands
    private let nBands = 24
    private var bandLo = [Int](), bandHi = [Int]()
    private var lowLo = 1, lowHi = 2
    private var bandsForBinHz: Float = 0
    private var bandHistory = [[Float]](repeating: [Float](repeating: -90, count: 24), count: 6)
    private var lowHistory = [Float](repeating: -90, count: 6)
    private var histPos = 0
    private var lowDbPeak: Float = -90
    private(set) var onsetStrength: Float = 0

    // Kick detection
    private var lowFluxHist = [Float](repeating: 0, count: 48)
    private var lowFluxIdx = 0
    private var timeSinceBeat: Float = 10
    private var beatTimes: [Double] = []
    private var clock: Double = 0

    // Tempo
    private let histLen = 512
    private var onsetHist: [Float]
    private var onsetIdx = 0
    private var onsetLocal = [Float](repeating: 0, count: 16)
    private var onsetLocalIdx = 0
    private var hopsSinceTempo = 0
    private var corr = [Float](repeating: 0, count: 160)
    private var linear: [Float]

    init(ring: SampleRing) {
        self.ring = ring
        fftSetup = vDSP_create_fftsetup(11, FFTRadix(kFFTRadix2))!
        func alloc(_ c: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: c)
            p.initialize(repeating: 0, count: c)
            return p
        }
        window = alloc(n); frame = alloc(n); windowed = alloc(n)
        real = alloc(n / 2); imag = alloc(n / 2); mag = alloc(n / 2)
        vDSP_hann_window(window, vDSP_Length(n), Int32(vDSP_HANN_NORM))
        onsetHist = [Float](repeating: 0, count: histLen)
        linear = [Float](repeating: 0, count: histLen)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
        [window, frame, windowed, real, imag, mag].forEach { $0.deallocate() }
    }

    /// Process all newly available audio. Call once per rendered frame.
    func update(dt: Float) {
        let total = ring.written
        if total - processed > ring.capacity - n {
            processed = max(0, total - hop * 4)   // fell behind (e.g. app was hidden) — skip ahead
        }
        while processed + hop <= total {
            processed += hop
            if ring.read(endingAt: processed, count: n, into: frame) {
                analyzeHop()
            }
        }
    }

    private func analyzeHop() {
        let hopDt = Float(Double(hop) / sampleRate)
        clock += Double(hopDt)
        func approach(_ v: inout Float, _ target: Float, _ tau: Float) {
            v += (target - v) * (1 - expf(-hopDt / tau))
        }
        func smoothAR(_ v: inout Float, _ target: Float, attack: Float, release: Float) {
            approach(&v, target, target > v ? attack : release)
        }

        // Loudness of the newest hop
        var ms: Float = 0
        vDSP_measqv(frame + (n - hop), 1, &ms, vDSP_Length(hop))
        let rms = sqrtf(ms)
        silenceTime = rms < 0.0004 ? silenceTime + hopDt : 0
        let silent = silenceTime > 1.0

        // FFT → magnitude spectrum
        vDSP_vmul(frame, 1, window, 1, windowed, 1, vDSP_Length(n))
        var split = DSPSplitComplex(realp: real, imagp: imag)
        windowed.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) {
            vDSP_ctoz($0, 2, &split, 1, vDSP_Length(n / 2))
        }
        vDSP_fft_zrip(fftSetup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        imag[0] = 0
        vDSP_zvabs(&split, 1, mag, 1, vDSP_Length(n / 2))
        var scale = 2 / Float(n)
        vDSP_vsmul(mag, 1, &scale, mag, 1, vDSP_Length(n / 2))

        let binHz = Float(sampleRate) / Float(n)
        func bin(_ hz: Float) -> Int { max(1, min(n / 2 - 1, Int(hz / binHz))) }

        // Band energies with automatic gain
        let edges: [(Float, Float)] = [(20, 150), (150, 500), (500, 2000), (2000, 6000), (6000, 16000)]
        let peakDecay = powf(0.5, hopDt / 8)
        var bandOut = [Float](repeating: 0, count: 5)
        for (b, e) in edges.enumerated() {
            let lo = bin(e.0), hi = max(bin(e.1), lo + 1)
            var s: Float = 0
            vDSP_meanv(mag + lo, 1, &s, vDSP_Length(hi - lo))
            let c = powf(s, 0.6)
            bandPeak[b] = max(max(c, bandPeak[b] * peakDecay), 0.002)
            let norm = silent ? 0 : min(1, c / bandPeak[b])
            let shaped = max(0, (norm - 0.15) / 0.85)
            smoothAR(&bandSmooth[b], shaped, attack: 0.02, release: 0.2)
            bandOut[b] = bandSmooth[b]
        }

        let lvl = powf(rms, 0.6)
        levelPeak = max(max(lvl, levelPeak * peakDecay), 0.01)
        smoothAR(&levelSmooth, silent ? 0 : min(1, lvl / levelPeak), attack: 0.03, release: 0.3)

        // Centroid (brightness)
        let hiBin = bin(10_000)
        var wsum: Float = 0, msum: Float = 0
        for i in 1..<hiBin {
            wsum += Float(i) * binHz * mag[i]
            msum += mag[i]
        }
        if msum > 1e-6 && !silent {
            let centroidHz = wsum / msum
            let c = max(0, min(1, log2f(max(centroidHz, 100) / 200) / log2f(8000 / 200)))
            approach(&centroidSmooth, c, 2.0)
        }

        // Onsets: rises (in dB) of pooled log-spaced bands, measured against the max of a few
        // hops back. Pooling + lag + a dB margin ignore the tiny periodic ripple that steady
        // tones produce and the random flicker of noise, which otherwise read as "rhythm".
        prepareBands(binHz: binHz)
        let past2 = (histPos + 4) % 6, past3 = (histPos + 3) % 6
        let past4 = (histPos + 2) % 6, past5 = (histPos + 1) % 6
        var bandRise: Float = 0
        for b in 0..<nBands {
            var e: Float = 0
            vDSP_measqv(mag + bandLo[b], 1, &e, vDSP_Length(bandHi[b] - bandLo[b]))
            let db = 10 * log10f(e + 1e-9)
            let ref = max(bandHistory[past2][b], bandHistory[past3][b])
            bandRise += max(0, db - ref - 1.5)
            bandHistory[histPos][b] = db
        }
        bandRise /= Float(nBands)

        var lowE: Float = 0
        vDSP_measqv(mag + lowLo, 1, &lowE, vDSP_Length(lowHi - lowLo))
        let lowDb = 10 * log10f(lowE + 1e-9)
        let lowRise = max(0, lowDb - max(lowHistory[past4], lowHistory[past5]))
        lowHistory[histPos] = lowDb
        histPos = (histPos + 1) % 6
        lowDbPeak = max(lowDb, lowDbPeak - 3 * hopDt)

        fluxPeak = max(max(bandRise, fluxPeak * peakDecay), 0.05)
        smoothAR(&fluxSmooth, silent ? 0 : min(1, bandRise / fluxPeak), attack: 0.01, release: 0.12)

        // Kick detection: a sharp low-band rise, well above its recent statistics
        lowFluxHist[lowFluxIdx] = lowRise
        lowFluxIdx = (lowFluxIdx + 1) % lowFluxHist.count
        var mean: Float = 0, sd: Float = 0
        vDSP_normalize(lowFluxHist, 1, nil, 1, &mean, &sd, vDSP_Length(lowFluxHist.count))
        timeSinceBeat += hopDt
        var beatNow = false
        if !silent,
           timeSinceBeat > 0.26,
           lowRise > 6,
           lowRise > mean + 1.5 * sd,
           lowDb > lowDbPeak - 24 {
            beatNow = true
            timeSinceBeat = 0
            features.beatCount += 1
            beatTimes.append(clock)
        }
        beatTimes.removeAll { clock - $0 > 8 }
        let beatRate = Float(beatTimes.count) / 8
        let regularity = kickRegularity()

        // Onset envelope (local-mean removed, half-wave rectified) for tempo
        let o = silent ? 0 : 0.15 * max(0, lowRise - 3) + bandRise
        approach(&onsetStrength, o, 3.0)
        onsetLocal[onsetLocalIdx] = o
        onsetLocalIdx = (onsetLocalIdx + 1) % onsetLocal.count
        var localMean: Float = 0
        vDSP_meanv(onsetLocal, 1, &localMean, vDSP_Length(onsetLocal.count))
        onsetHist[onsetIdx] = max(0, o - localMean)
        onsetIdx = (onsetIdx + 1) % histLen

        hopsSinceTempo += 1
        if hopsSinceTempo >= 24 {
            hopsSinceTempo = 0
            estimateTempo(hopRate: 1 / hopDt)
        }

        // Beat phase: free-running at the estimated tempo, nudged by detected kicks
        var f = features
        if f.bpm > 0 {
            f.beatPhase += f.bpm / 60 * hopDt
            if beatNow {
                let err = f.beatPhase - f.beatPhase.rounded()
                f.beatPhase -= err * 0.5
            }
            f.beatPhase -= floorf(f.beatPhase)
        } else if beatNow {
            f.beatPhase = 0
        }

        // Vibe: rhythmic regularity + kick rate, smoothed over several seconds
        if !silent {
            // Three independent pieces of evidence must agree before music counts as "driving":
            //  - the onset envelope repeats at a tempo (periodicity),
            //  - the onsets are actually punchy, not faint ripples of hiss/flutter (strength),
            //  - the detected kicks land on a steady grid (regularity).
            // Washy, slowly looping ambient (e.g. Basinski) can fake the first one, never all three.
            let p = smoothstep(0.25, 0.6, f.periodicity)
            let g = smoothstep(0.2, 0.6, onsetStrength)
            let raw = g * p * (0.6 + 0.4 * regularity)
            approach(&f.vibe, raw, 4.0)
        }

        f.beat = beatNow ? 1 : f.beat * expf(-hopDt * 5.5)
        f.bass = bandOut[0]; f.lowMid = bandOut[1]; f.mid = bandOut[2]
        f.high = bandOut[3]; f.air = bandOut[4]
        f.level = levelSmooth
        f.flux = fluxSmooth
        f.centroid = centroidSmooth
        f.beatRate = beatRate
        f.kickRegularity = regularity
        f.silent = silent
        approach(&f.energySlow, levelSmooth, 3.0)
        features = f
    }

    /// Fraction of recent kick intervals that sit on a steady grid (≈1× or 2× the median
    /// interval), remapped so random intervals score ~0 and four-on-the-floor scores ~1.
    private func kickRegularity() -> Float {
        guard beatTimes.count >= 5 else { return 0 }
        var intervals: [Double] = []
        for i in 1..<beatTimes.count { intervals.append(beatTimes[i] - beatTimes[i - 1]) }
        let median = intervals.sorted()[intervals.count / 2]
        guard median > 0.2, median < 1.5 else { return 0 }
        var onGrid = 0
        for x in intervals {
            let ratio = x / median
            if [0.5, 1.0, 2.0].contains(where: { abs(ratio - $0) < 0.1 * $0 }) { onGrid += 1 }
        }
        return smoothstep(0.45, 0.85, Float(onGrid) / Float(intervals.count))
    }

    private func prepareBands(binHz: Float) {
        guard binHz != bandsForBinHz else { return }
        bandsForBinHz = binHz
        let maxBin = n / 2 - 1
        func b(_ hz: Float) -> Int { max(1, min(maxBin, Int(hz / binHz))) }
        bandLo = []; bandHi = []
        for k in 0..<nBands {
            let lo = 40 * powf(300, Float(k) / Float(nBands))
            let hi = 40 * powf(300, Float(k + 1) / Float(nBands))
            let l = b(lo)
            bandLo.append(l)
            bandHi.append(max(l + 1, b(hi)))
        }
        lowLo = b(40); lowHi = max(lowLo + 2, b(160))
    }

    private func estimateTempo(hopRate: Float) {
        // Unroll the circular history oldest → newest and remove the mean.
        let L = histLen
        for i in 0..<L { linear[i] = onsetHist[(onsetIdx + i) % L] }
        var mean: Float = 0
        vDSP_meanv(linear, 1, &mean, vDSP_Length(L))
        var negMean = -mean
        vDSP_vsadd(linear, 1, &negMean, &linear, 1, vDSP_Length(L))
        var r0: Float = 0
        vDSP_dotpr(linear, 1, linear, 1, &r0, vDSP_Length(L))
        guard r0 > 1e-9 else {
            features.periodicity *= 0.8
            return
        }

        let minLag = max(2, Int(hopRate * 60 / 185))   // ~185 BPM
        let maxLag = Int(hopRate * 60 / 78)            // ~78 BPM
        let top = min(corr.count - 1, maxLag * 2 + 1)
        linear.withUnsafeBufferPointer { x in
            for lag in 1...top {
                var s: Float = 0
                vDSP_dotpr(x.baseAddress! + lag, 1, x.baseAddress!, 1, &s, vDSP_Length(L - lag))
                let c = s / r0 * Float(L) / Float(L - lag)
                // Average the autocorrelation over ~4 s of estimates: the true tempo keeps
                // accumulating while momentary competing peaks wash out.
                corr[lag] += (c - corr[lag]) * 0.12
            }
        }

        var best = minLag
        var bestScore = -Float.greatestFiniteMagnitude
        var meanR: Float = 0
        for lag in minLag...maxLag {
            meanR += corr[lag]
            let bpm = hopRate * 60 / Float(lag)
            let prior = expf(-0.5 * powf(log2f(bpm / 125) / 0.9, 2))
            let score = (corr[lag] + 0.5 * corr[min(top, lag * 2)]) * prior
            if score > bestScore { bestScore = score; best = lag }
        }
        meanR /= Float(maxLag - minLag + 1)

        // Sub-hop refinement
        var lagF = Float(best)
        if best > minLag && best < maxLag {
            let a = corr[best - 1], b = corr[best], c = corr[best + 1]
            let denom = a - 2 * b + c
            if abs(denom) > 1e-6 { lagF += 0.5 * (a - c) / denom }
        }

        // Regular-but-feeble onsets (e.g. slow swells) shouldn't count as a beat.
        let periodicity = max(0, corr[best] - max(0, meanR))
        features.periodicity += (periodicity - features.periodicity) * 0.5
        if features.periodicity > 0.08 {
            let bpm = hopRate * 60 / lagF
            features.bpm = features.bpm == 0 || abs(bpm / features.bpm - 1) > 0.08
                ? bpm : features.bpm + (bpm - features.bpm) * 0.3
        } else if features.periodicity < 0.04 {
            features.bpm = 0
        }
    }
}

@inline(__always)
func smoothstep(_ a: Float, _ b: Float, _ x: Float) -> Float {
    let t = max(0, min(1, (x - a) / (b - a)))
    return t * t * (3 - 2 * t)
}
