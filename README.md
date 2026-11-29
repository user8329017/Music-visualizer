# Resonance

A native macOS music visualizer that listens to **whatever is playing on your Mac**
(YouTube, SoundCloud, Spotify, anything) and paints evolving, generative art in
response. No virtual audio driver needed.

| Style | For | What it does |
|---|---|---|
| **Haze** (default) | everything | Soft, out-of-focus ink blobs drift across a printed sheet. Each blob's density runs through a 4-color ink ramp (ground → halo → core), so blobs get ringed halos. Each new "print" picks one of 26 ink palettes and a layout: drifting blobs, smeared streaks, marbled liquid ribbons, or a loose lattice of ringed dots, sometimes traced with fine contour lines. Paper grain and fibers, dust, halftone screens, dots printed in a second ink, airbrush spray, dash streaks, scratch lines and plate misregistration fade in and out as each print evolves. **It follows the music's vibe:** ambient stays soft, slow and calm, while driving tracks get more, smaller, crisper blobs that punch on kicks, punchier inks, plates that jump out of register and scanner-glitch streaks on each kick, and a new print every 32 kicks. |
| **Rothko** | manual pick | Soft-edged stacked color fields that breathe with the bass, fray with the mids and glow from within. The composition re-divides and the palette drifts over minutes. |

## Run it

Requires macOS 14.2+ on Apple Silicon. Command Line Tools are enough; Xcode isn't needed.

```bash
./build.sh
```

```bash
open build/Resonance.app
```

The first launch asks for **System Audio Recording** permission. If you dismiss
it, enable Resonance under *System Settings › Privacy & Security › Screen & System
Audio Recording*. (Rebuilding re-signs the app ad hoc, so macOS may ask again.)

### Controls

| Key | Action |
|---|---|
| `1` / `2` | Haze / Rothko (switching crossfades over about 3.5 s) |
| `E` | Evolve now (new composition and palette) |
| `Q` | Cycle render quality (Low / Balanced / High) |
| `F` | Toggle full screen |
| `H` | Hide or show the controls (they also fade after 3 s without mouse movement) |

## How it works

```
system audio ──► Core Audio process tap ──► ring buffer ──► analyzer (≈94 Hz hops)
                 (SystemAudioTap.swift)                     (AudioAnalyzer.swift)
                                                                   │ bands, kicks, tempo, vibe
                                                                   ▼
                     Evolver.swift ──► compositions & palettes ──► Renderer.swift ──► Shaders.metal
                     (slow random walks, phrase-triggered jumps)   (feedback + bloom passes)
```

- **Audio**: a global `CATapDescription` tap plus a private aggregate device, mixed to
  mono. It rebuilds itself when the output device changes (for example, headphones).
- **Analysis**: 2048-point FFT, five auto-gained bands, onset detection on 24
  log-spaced bands (dB rises compared against a lagged max, which ignores the ripple
  of steady tones and noise), kick detection, and tempo from a time-averaged onset
  autocorrelation.
- **Vibe** = rhythmic periodicity × onset strength × kick regularity, smoothed over several
  seconds. All three must agree, so looping ambient (for example, Basinski) can't pass as techno.
  Haze blends from its ambient look to its driving look as the vibe moves (smoothed over about 2 s).
- **Shaders** are compiled at runtime from `Shaders.metal`, so you can edit them and
  rebuild without Xcode.

## App icon

The icon is a Haze print rendered by the app itself. To pick a different one, preview
every palette and composition, then rebuild the icon from your choice (`palette:seed`):

```bash
build/Resonance.app/Contents/MacOS/Resonance --icon /tmp/icons
```

```bash
./make-icon.sh 6:1 && ./build.sh
```

## Diagnostics

```bash
build/Resonance.app/Contents/MacOS/Resonance --selftest
```
Runs synthetic techno, house, ambient, noise and silence through the analyzer and prints vibe and BPM.

```bash
build/Resonance.app/Contents/MacOS/Resonance --snapshot snapshots
```
Renders stills of each style to PNG.

```bash
build/Resonance.app/Contents/MacOS/Resonance --gallery gallery
```
Renders one still per Haze recipe (palette, layout and print texture). Add `big` for full-size images or `drive` for the driving look.

```bash
build/Resonance.app/Contents/MacOS/Resonance --bench
```
Measures GPU milliseconds per frame at full-screen Retina size for each quality level.

```bash
open --env RESONANCE_DEBUG=1 --stdout /tmp/resonance.log build/Resonance.app
```
Logs live analyzer values once per second.

## Ideas for next steps

- More Haze variety from more reference images. Palettes and recipes live in `Evolver.swift` (`hazePalettes`, `newHaze`).
- Use the beat phase in the shaders for tighter on-beat motion.
- A menu-bar mode, or a "desktop wallpaper" window that sits behind other windows.
