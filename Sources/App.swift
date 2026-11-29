import SwiftUI
import MetalKit
import AppKit

// MARK: - Entry point

@main
enum Entry {
    @MainActor
    static func main() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--snapshot") {
            let dir = i + 1 < args.count ? args[i + 1] : "snapshots"
            Snapshot.run(outDir: dir)
            return
        }
        if let i = args.firstIndex(of: "--icon") {
            let dir = i + 1 < args.count ? args[i + 1] : "icon"
            let picks = i + 2 < args.count ? args[i + 2] : nil
            Snapshot.icons(outDir: dir, only: picks)
            return
        }
        if let i = args.firstIndex(of: "--gallery") {
            let dir = i + 1 < args.count ? args[i + 1] : "gallery"
            Snapshot.gallery(outDir: dir, driving: args.contains("drive"), big: args.contains("big"))
            return
        }
        if args.contains("--bench") {
            Snapshot.bench()
            return
        }
        if args.contains("--selftest") {
            SelfTest.run()
            return
        }
        ResonanceApp.main()
    }
}

// MARK: - Model

enum VizMode: String, CaseIterable, Identifiable {
    case haze = "Haze"
    case rothko = "Rothko"
    var id: String { rawValue }
}

enum Quality: Int, CaseIterable {
    case low, balanced, high
    var renderScale: Float {
        switch self {
        case .low: return 0.45
        case .balanced: return 0.8
        case .high: return 1.0
        }
    }
    var label: String {
        switch self {
        case .low: return "Low"
        case .balanced: return "Balanced"
        case .high: return "High"
        }
    }
}

@MainActor
final class VizModel: ObservableObject {
    @Published var mode: VizMode = .haze
    @Published var quality: Quality = .balanced
    @Published var activeStyleName = "Haze"
    @Published var bpm: Int = 0
    @Published var vibe: Double = 0
    @Published var status = "Starting…"
    @Published var hudVisible = true
    @Published var hudEnabled = true

    /// Set by the menu; consumed by the renderer.
    var evolveRequested = false

    let ring = SampleRing(capacity: 1 << 15)
    lazy var analyzer = AudioAnalyzer(ring: ring)
    private var tap: SystemAudioTap?
    private var silentSince: Date?

    private var lastMouse = NSPoint.zero
    private var lastActivity = Date()
    private var idleTimer: Timer?

    func startAudio() {
        guard tap == nil else { return }
        let tap = SystemAudioTap(ring: ring)
        tap.onFormatChange = { [weak self] rate in
            Task { @MainActor in self?.analyzer.sampleRate = rate }
        }
        do {
            try tap.start()
            analyzer.sampleRate = tap.sampleRate
            status = "Listening to system audio"
            self.tap = tap
        } catch {
            status = "Audio capture failed — \(error)"
        }
        startIdleWatcher()
    }

    /// Called by the renderer a few times per second.
    func updateStats(style: String, bpm: Float, vibe: Float, silent: Bool) {
        if activeStyleName != style { activeStyleName = style }
        let b = bpm > 0 ? Int(bpm.rounded()) : 0
        if self.bpm != b { self.bpm = b }
        if abs(self.vibe - Double(vibe)) > 0.01 { self.vibe = Double(vibe) }

        guard tap != nil else { return }
        if silent {
            if silentSince == nil { silentSince = Date() }
            if let s = silentSince, Date().timeIntervalSince(s) > 4 {
                let msg = "No audio — play something, or allow Resonance in System Settings › Privacy & Security › Screen & System Audio Recording"
                if status != msg { status = msg }
            }
        } else {
            silentSince = nil
            if status != "Listening to system audio" { status = "Listening to system audio" }
        }
    }

    func cycleQuality() {
        let all = Quality.allCases
        quality = all[(quality.rawValue + 1) % all.count]
        status = "Quality: \(quality.label)"
        poke()
    }

    func poke() {
        lastActivity = Date()
        if hudEnabled && !hudVisible { withAnimation(.easeOut(duration: 0.25)) { hudVisible = true } }
    }

    private func startIdleWatcher() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.idleTick() }
        }
    }

    private func idleTick() {
        let m = NSEvent.mouseLocation
        if m != lastMouse {
            lastMouse = m
            poke()
        }
        let idle = Date().timeIntervalSince(lastActivity) > 3.0
        if (idle || !hudEnabled) && hudVisible {
            withAnimation(.easeIn(duration: 0.6)) { hudVisible = false }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }
}

// MARK: - App

struct ResonanceApp: App {
    @StateObject private var model = VizModel()

    var body: some Scene {
        WindowGroup("Resonance") {
            ContentView()
                .environmentObject(model)
                .frame(minWidth: 480, minHeight: 300)
                .background(Color.black)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands {
            CommandMenu("Visualizer") {
                Button("Haze (follows the music)") { model.mode = .haze; model.poke() }
                    .keyboardShortcut("1", modifiers: [])
                Button("Rothko Fields") { model.mode = .rothko; model.poke() }
                    .keyboardShortcut("2", modifiers: [])
                Divider()
                Button("Evolve Now") { model.evolveRequested = true }
                    .keyboardShortcut("e", modifiers: [])
                Button("Cycle Quality") { model.cycleQuality() }
                    .keyboardShortcut("q", modifiers: [])
                Button("Toggle Controls") {
                    model.hudEnabled.toggle()
                    if model.hudEnabled { model.poke() }
                }
                .keyboardShortcut("h", modifiers: [])
                Button("Toggle Full Screen") { NSApp.keyWindow?.toggleFullScreen(nil) }
                    .keyboardShortcut("f", modifiers: [])
            }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: VizModel

    var body: some View {
        ZStack(alignment: .bottom) {
            MetalView(model: model)
                .ignoresSafeArea()
            if model.hudVisible {
                HUDView()
                    .padding(.bottom, 28)
                    .transition(.opacity)
            }
        }
        .onAppear { model.startAudio() }
    }
}

struct HUDView: View {
    @EnvironmentObject var model: VizModel

    var body: some View {
        VStack(spacing: 10) {
            Picker("Style", selection: $model.mode) {
                ForEach(VizMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 200)

            HStack(spacing: 14) {
                Text(model.activeStyleName)
                if model.bpm > 0 { Text("\(model.bpm) BPM").monospacedDigit() }
                HStack(spacing: 6) {
                    Text("ambient")
                    VibeMeter(value: model.vibe).frame(width: 80, height: 5)
                    Text("driving")
                }
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)

            Text(model.status)
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)

            Text("1 Haze · 2 Rothko · E evolve · Q quality · F full screen · H hide")
                .font(.system(size: 9))
                .foregroundStyle(.quaternary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .environment(\.colorScheme, .dark)
    }
}

struct VibeMeter: View {
    var value: Double
    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.12))
                Capsule()
                    .fill(LinearGradient(colors: [Color(red: 0.75, green: 0.35, blue: 0.2),
                                                  Color(red: 0.3, green: 0.85, blue: 1.0)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(5, geo.size.width * value))
            }
        }
    }
}

// MARK: - Metal view bridge

struct MetalView: NSViewRepresentable {
    let model: VizModel

    final class Coordinator {
        var renderer: Renderer?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView()
        guard let device = MTLCreateSystemDefaultDevice() else {
            DispatchQueue.main.async { model.status = "Metal is unavailable on this Mac" }
            return view
        }
        view.device = device
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.preferredFramesPerSecond = 60
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.framebufferOnly = true
        do {
            let renderer = try Renderer(device: device, outputFormat: view.colorPixelFormat,
                                        analyzer: model.analyzer, model: model)
            context.coordinator.renderer = renderer
            view.delegate = renderer
        } catch {
            let msg = "Renderer failed: \(error)"
            FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
            DispatchQueue.main.async { model.status = msg }
        }
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {}
}
