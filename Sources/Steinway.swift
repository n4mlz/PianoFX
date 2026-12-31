import AVFoundation
import Synchronization

// Reads only the consolidated, stereo Steinway Grand Piano 2 shipped with Logic/GarageBand.
// All offsets are validated before the audio thread sees the sample map.
final class Steinway: @unchecked Sendable {
    private static let logic = "/Library/Application Support/Logic/"
    private static let instrument = logic + "Sampler Instruments/01 Acoustic Pianos/Steinway Grand Piano 2.exs"
    private static let recording = logic + "EXS Factory Samples/01 Acoustic Pianos/Steinway Piano_consolidated.caf"
    static var installed: Bool {
        [instrument, recording].allSatisfy { FileManager.default.isReadableFile(atPath: $0) }
    }

    private struct Zone {
        var start = 0, split = 0, tailOffset = 0, end = 0
        var step = 0.0
        var level: Float = 1
    }

    private struct Voice {
        var zone = Zone()
        var channel = 0, note = 0, order = 0
        var down = false
        var position = 0.0
        var gain: Float = 0, decay: Float = 1
    }

    private let samples: AVAudioPCMBuffer
    private let pcm: UnsafePointer<SIMD2<Int16>>
    private let map: [Zone]
    private let rate: Double
    private let voices = UnsafeMutablePointer<Voice>.allocate(capacity: 128)
    private var serial = 0
    private var sustain: UInt16 = 0

    // MIDI and pointer input can arrive concurrently. Only the render thread touches voices.
    private final class Slot { let word = Atomic<UInt32>(0) }
    private let slots = (0..<2048).map { _ in Slot() }
    private let head = Atomic<Int>(0), tail = Atomic<Int>(0)
    private let resetThrough = Atomic<Int>(-1)

    init(rate: Double) throws {
        let invalid = Problem("Steinway の音源構成が一致しません")
        let file = try AVAudioFile(
            forReading: URL(fileURLWithPath: Self.recording),
            commonFormat: .pcmFormatInt16, interleaved: true)
        guard file.processingFormat.sampleRate == 44100, file.processingFormat.channelCount == 2,
            file.length == 45_988_864,
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))
        else { throw invalid }
        let data = try Data(contentsOf: URL(fileURLWithPath: Self.instrument))
        guard data.count == 52756, data[20..<34].starts(with: "Steinway D-274".utf8) else { throw invalid }
        func uint(_ i: Int) -> Int {
            Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i, as: UInt32.self) }.littleEndian)
        }
        try file.read(into: buffer)
        guard buffer.frameLength == file.length, let channels = buffer.int16ChannelData else { throw invalid }
        let dataPCM = UnsafeRawPointer(channels[0]).assumingMemoryBound(to: SIMD2<Int16>.self)
        var zones = [Zone](repeating: Zone(), count: 8 * 128)
        for i in 0..<224 {
            let p = 124 + i * 212
            guard data[p + 3] == 65, uint(p + 4) == 128, uint(p + 8) == i else { throw invalid }
            let z = p + 84
            let root = Int(data[z + 1])
            let low = Int(data[z + 6])
            let high = Int(data[z + 7])
            let group = uint(z + 88)
            let start = uint(z + 12)
            let split = uint(z + 16)
            let tailStart = uint(z + 116)
            let end = uint(z + 120)
            guard root <= 127, low <= high, high <= 127, group < 20, start + 6000 < split,
                split <= file.length, tailStart + 128 < end, end <= file.length
            else { throw invalid }
            let layer = group < 16 ? group / 4 : group - 12
            // Balance attack energy across velocity layers without flattening the treble decay.
            var sum = 0.0
            for frame in start..<(start + 6000) {
                let l = Double(dataPCM[frame].x)
                let r = Double(dataPCM[frame].y)
                sum += l * l + r * r
            }
            let rms = sqrt(sum / 12000)
            guard rms > 1 else { throw invalid }
            let target = 9500 * exp2(-Double(max(0, root - 78)) / 25)
            let level = Float(min(1.65, max(0.6, target / rms)))
            for key in low...high {
                let step = 44100.0 / rate * exp2(Double(key - root) / 12)
                zones[128 * layer + key] = Zone(
                    start: start, split: split - start, tailOffset: tailStart - (split - start),
                    end: split - start + end - tailStart, step: step, level: level)
            }
        }
        guard zones.allSatisfy({ $0.step > 0 }) else { throw invalid }
        self.rate = rate
        samples = buffer
        pcm = dataPCM
        map = zones
        voices.initialize(repeating: Voice(), count: 128)
    }

    deinit {
        voices.deinitialize(count: 128)
        voices.deallocate()
    }

    func enqueue(_ bytes: UnsafePointer<UInt8>) {
        let message = UInt32(bytes[0]) << 16 | UInt32(bytes[1]) << 8 | UInt32(bytes[2])
        var next = head.load(ordering: .relaxed)
        while true {
            if next - tail.load(ordering: .acquiring) >= slots.count {
                panic()
                return
            }
            let result = head.compareExchange(expected: next, desired: next + 1, ordering: .relaxed)
            if result.exchanged { break }
            next = result.original
        }
        slots[next & 2047].word.store(message, ordering: .releasing)
    }

    func panic() { resetThrough.store(head.load(ordering: .acquiring), ordering: .releasing) }

    private func release(_ i: Int) {
        if voices[i].note >= 90 { return }  // The treble strings have no dampers.
        let seconds = 0.13 + 0.29 * max(0, Double(75 - voices[i].note) / 54)
        voices[i].decay = Float(exp(-6.9 / (seconds * rate)))
    }

    private func event(_ message: UInt32) {
        let channel = Int((message >> 16) & 15)
        let bit = UInt16(1) << channel
        let key = Int((message >> 8) & 127)
        let value = Int(message & 127)
        let pedal = sustain & bit != 0
        switch message >> 20 {
        case 9:
            let layer = (value < 40 ? 0 : value < 60 ? 1 : value < 90 ? 2 : 3) + (pedal ? 4 : 0)
            let zone = map[layer * 128 + key]
            var slot = 0
            for i in 0..<128 {
                let v = voices[i]
                if v.gain == 0 || v.gain < voices[slot].gain { slot = i }
                if v.gain > 0 && v.note == key && v.channel == channel && !v.down {
                    voices[i].decay = min(v.decay, Float(exp(-6.9 / (0.18 * rate))))
                }
            }
            serial &+= 1
            let velocity = Float(value) / 127
            let level = (0.024 + 0.976 * velocity * sqrt(velocity)) * 0.30 * zone.level
            voices[slot] = Voice(zone: zone, channel: channel, note: key, order: serial, down: true, gain: level)
        case 8:
            var oldest = -1
            for i in 0..<128 where voices[i].down && voices[i].channel == channel && voices[i].note == key {
                if oldest == -1 || voices[i].order < voices[oldest].order { oldest = i }
            }
            if oldest >= 0 {
                voices[oldest].down = false
                if !pedal { release(oldest) }
            }
        case 11:
            if key == 64 && value >= 64 {
                sustain |= bit
                return
            }
            if key != 123 { sustain &= ~bit }
            for i in 0..<128 where voices[i].channel == channel && voices[i].gain > 0 {
                if key == 120 {
                    voices[i] = Voice()
                    continue
                }
                if key == 123 { voices[i].down = false }
                if !voices[i].down && sustain & bit == 0 && voices[i].decay == 1 { release(i) }
            }
        default: break
        }
    }

    func render(_ frames: Int, _ buffers: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let list = UnsafeMutableAudioBufferListPointer(buffers)
        guard list.count == 2, let l = list[0].mData, let r = list[1].mData else { return kAudio_ParamError }
        let left = l.assumingMemoryBound(to: Float.self)
        let right = r.assumingMemoryBound(to: Float.self)
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        var index = tail.load(ordering: .relaxed)
        let cutoff = resetThrough.exchange(-1, ordering: .acquiringAndReleasing)
        if cutoff >= 0 {
            voices.update(repeating: Voice(), count: 128)
            sustain = 0
        }
        let end = head.load(ordering: .acquiring)
        while index < end {
            let next = slots[index & 2047].word.exchange(0, ordering: .acquiringAndReleasing)
            if next == 0 { break }
            if index >= cutoff { event(next) }
            index += 1
        }
        tail.store(index, ordering: .releasing)
        for i in 0..<128 where voices[i].gain > 0 {
            var voice = voices[i]
            let z = voice.zone
            for f in 0..<frames {
                let n = Int(voice.position)
                if n >= z.end - 1 || voice.gain < 0.000001 {
                    voice = Voice()
                    break
                }
                // Each velocity has its own attack followed by a shared recorded decay.
                let a = pcm[n + (n < z.split ? z.start : z.tailOffset)]
                let b = pcm[n + 1 + (n + 1 < z.split ? z.start : z.tailOffset)]
                let fraction = Float(voice.position - Double(n))
                let x = SIMD2<Float>(a)
                let y = SIMD2<Float>(b)
                let fade = min(1, Float(n) / 24, Float(z.end - n) / 4096)
                let v = (x + (y - x) * fraction) * (voice.gain * fade / 32768)
                left[f] += v.x
                right[f] += v.y
                voice.position += z.step
                voice.gain *= voice.decay
            }
            voices[i] = voice
        }
        // A linked soft knee keeps the stereo image centered on very dense chords.
        for f in 0..<frames {
            let peak = max(abs(left[f]), abs(right[f]))
            if peak > 1 {
                let scale = (1 + 0.32 * tanh((peak - 1) / 0.32)) / peak
                left[f] *= scale
                right[f] *= scale
            }
        }
        return noErr
    }
}
