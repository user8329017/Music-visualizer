import Foundation
import CoreAudio
import AudioToolbox

/// Thread-safe circular buffer of mono samples, written by the audio IO thread
/// and read by the analyzer on the main thread.
final class SampleRing {
    let capacity: Int
    private var buffer: [Float]
    private var total = 0
    private let lock = NSLock()

    init(capacity: Int) {
        self.capacity = capacity
        self.buffer = [Float](repeating: 0, count: capacity)
    }

    /// Absolute number of samples ever written.
    var written: Int {
        lock.lock(); defer { lock.unlock() }
        return total
    }

    func write(_ src: UnsafePointer<Float>, count: Int) {
        guard count > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        var remaining = count
        var s = src
        var idx = total % capacity
        buffer.withUnsafeMutableBufferPointer { buf in
            while remaining > 0 {
                let n = min(remaining, capacity - idx)
                (buf.baseAddress! + idx).update(from: s, count: n)
                s += n
                remaining -= n
                idx = 0
            }
        }
        total += count
    }

    /// Copies `count` samples ending at absolute position `end`. Returns false if
    /// that range isn't (or is no longer) in the buffer.
    func read(endingAt end: Int, count: Int, into dst: UnsafeMutablePointer<Float>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let start = end - count
        guard end <= total, start >= 0, start >= total - capacity else { return false }
        var idx = start % capacity
        var remaining = count
        var d = dst
        buffer.withUnsafeBufferPointer { buf in
            while remaining > 0 {
                let n = min(remaining, capacity - idx)
                d.update(from: buf.baseAddress! + idx, count: n)
                d += n
                remaining -= n
                idx = 0
            }
        }
        return true
    }
}

/// Captures everything playing on the Mac using a Core Audio process tap
/// (macOS 14.2+). No virtual audio driver needed — macOS asks once for
/// "System Audio Recording" permission.
final class SystemAudioTap {
    struct CAError: Error, CustomStringConvertible {
        let what: String
        let status: OSStatus
        var description: String { "\(what) (OSStatus \(status))" }
    }

    private let ring: SampleRing
    private(set) var sampleRate: Double = 48_000
    var onFormatChange: ((Double) -> Void)?

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private let ioQueue = DispatchQueue(label: "resonance.audio.io", qos: .userInteractive)
    private var listenerInstalled = false

    // Scratch buffer for the mono mixdown (only touched on ioQueue).
    private let scratchCapacity = 16_384
    private let scratch: UnsafeMutablePointer<Float>

    init(ring: SampleRing) {
        self.ring = ring
        scratch = .allocate(capacity: scratchCapacity)
        scratch.initialize(repeating: 0, count: scratchCapacity)
    }

    deinit {
        stop()
        scratch.deallocate()
    }

    func start() throws {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.name = "Resonance Visualizer Tap"
        desc.muteBehavior = .unmuted
        desc.isPrivate = true

        var err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr else { throw CAError(what: "Could not create system audio tap", status: err) }

        // Read the tap's stream format.
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        err = AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd)
        if err == noErr, asbd.mSampleRate > 0 { sampleRate = asbd.mSampleRate }

        let outputUID = try Self.defaultOutputDeviceUID()
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Resonance Tap Device",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString,
            ]],
        ]
        err = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &aggregateID)
        guard err == noErr else { stop(); throw CAError(what: "Could not create aggregate device", status: err) }

        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, ioQueue) { [weak self] _, inInput, _, _, _ in
            self?.handle(inInput)
        }
        guard err == noErr else { stop(); throw CAError(what: "Could not create IO proc", status: err) }

        err = AudioDeviceStart(aggregateID, procID)
        guard err == noErr else { stop(); throw CAError(what: "Could not start audio device", status: err) }

        installOutputChangeListener()
        onFormatChange?(sampleRate)
    }

    func stop() {
        if aggregateID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggregateID, procID)
                AudioDeviceDestroyIOProcID(aggregateID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        procID = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    /// Mixes all incoming channels to mono and pushes them into the ring.
    private func handle(_ input: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard abl.count > 0 else { return }

        var frames = 0
        var first = true
        var totalChannels = 0
        for buf in abl {
            guard let data = buf.mData else { continue }
            let ch = max(1, Int(buf.mNumberChannels))
            let n = min(scratchCapacity, Int(buf.mDataByteSize) / (MemoryLayout<Float>.size * ch))
            let samples = data.assumingMemoryBound(to: Float.self)
            if first {
                frames = n
                for i in 0..<n {
                    var s: Float = 0
                    for c in 0..<ch { s += samples[i * ch + c] }
                    scratch[i] = s
                }
                first = false
            } else {
                let m = min(n, frames)
                for i in 0..<m {
                    var s: Float = 0
                    for c in 0..<ch { s += samples[i * ch + c] }
                    scratch[i] += s
                }
            }
            totalChannels += ch
        }
        guard frames > 0, totalChannels > 0 else { return }
        let g = 1 / Float(totalChannels)
        for i in 0..<frames { scratch[i] *= g }
        ring.write(scratch, count: frames)
    }

    /// Rebuild the tap when the default output changes (e.g. headphones plugged in).
    private func installOutputChangeListener() {
        guard !listenerInstalled else { return }
        listenerInstalled = true
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, DispatchQueue.main) { [weak self] _, _ in
            guard let self else { return }
            self.stop()
            try? self.start()
        }
    }

    static func defaultOutputDeviceUID() throws -> String {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        var err = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &deviceID)
        guard err == noErr else { throw CAError(what: "No default output device", status: err) }

        var uid: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        err = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &uid)
        guard err == noErr, let uid else { throw CAError(what: "Could not read output device UID", status: err) }
        return uid.takeRetainedValue() as String
    }
}
