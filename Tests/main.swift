import AVFoundation
import CoreMIDI
import MetalKit

func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    if !condition() {
        print("FAIL:", label)
        exit(1)
    }
}

func events() {
    let scene = Performance()
    scene.showing = true
    let feed = Feed(Touch(channel: 2), send: nil)
    var list = MIDIEventList()
    withUnsafeMutablePointer(to: &list) { p in
        let packet = MIDIEventListInit(p, ._1_0)
        let data: [UInt32] = [0x2090_3c64, 0x2091_3c64, 0x20b1_407f, 0x2091_3c00, 0x2091_3c38]
        _ = MIDIEventListAdd(p, MemoryLayout<MIDIEventList>.size, packet, mach_absolute_time(), data.count, data)
        feed.receive(p)
    }
    feed.drain(into: scene)
    expect(
        scene.notes.count == 2 && scene.notes[0].up.isFinite && !scene.notes[0].damp.isFinite,
        "retrigger while sustained")
    feed.push(0, 0xb1, 64, 0)
    feed.drain(into: scene)
    expect(scene.notes[0].damp.isFinite && !scene.notes[1].up.isFinite, "pedal up")
    scene.showing = false
    expect(scene.notes.count == 1, "practice mode keeps held notes")
    feed.push(0, 0x81, 60, 0)
    feed.drain(into: scene)
    expect(scene.notes.isEmpty, "release")
    let inverted = Feed(Touch(curve: 2, invert: true), send: nil)
    inverted.push(0, 0xb0, 64, 0)
    inverted.push(0, 0x90, 21, 64)
    inverted.drain(into: scene)
    expect(scene.sustain.contains(0) && scene.last?.value == 32, "per-device calibration")
    print("MIDI / pedal / curve OK")
}

func audio(_ bank: String = "") throws {
    let start = clockTime()
    let piano = try Piano(output: nil, touch: Touch(bank: bank), offline: true)
    print("Load", piano.instrumentName, clockTime() - start, piano.fallback ?? "OK")
    expect(piano.fallback == nil, "instrument")
    expect(
        (piano.grand != nil)
            == ((bank == Piano.steinwayID || (bank.isEmpty && Piano.salamander == nil)) && Steinway.installed),
        "instrument selected")
    defer { piano.stop() }
    piano.mix(volume: 0.8, room: 0)
    let engine = piano.engine
    let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 512)!
    func render(_ blocks: Int) throws -> Float {
        var peak: Float = 0
        for _ in 0..<blocks {
            let status = try engine.renderOffline(64, to: buffer)
            expect(status == .success, "render offline")
            for i in 0..<Int(buffer.frameLength) {
                peak = max(peak, abs(buffer.floatChannelData![0][i]))
            }
        }
        return peak
    }
    _ = try render(5)
    let port = Feed(Touch(), send: piano.send)
    port.push(0, 0x90, 60, 100)
    var attack = 0
    var peak: Float = 0
    for block in 0..<80 {
        let x = try render(1)
        if peak < 0.0001 && x >= 0.0001 { attack = block }
        peak = max(peak, x)
    }
    print("First active block (0-based)", attack)
    print("Offline 64-frame blocks, peak:", peak)
    expect(peak > 0.001 && peak < 1, "piano output")
    port.push(0, 0xb0, 64, 127)
    port.push(0, 0x80, 60, 0)
    _ = try render(280)
    let held = try render(100)
    port.push(0, 0xb0, 64, 0)
    _ = try render(600)
    let tail = try render(80)
    print("Pedal held:", held, "released:", tail)
    expect(held > 0.0001 && tail < held * 0.25, "sustain")
    port.push(0, 0x9f, 60, 48)
    let quiet = try render(80)
    expect(quiet > 0 && quiet < peak, "audition channel / velocity")
    piano.panic()
    _ = try render(20)
    let silence = try render(20)
    print("After panic", silence)
    expect(silence < 0.0001, "panic")
    if bank.isEmpty && Piano.salamander != nil {
        expect(piano.instrumentName.contains("Salamander"), "default SoundFont")
        var cases = 0
        for key: UInt8 in 21...108 {
            for velocity: UInt8 in [24, 30, 35, 40, 45, 48, 54, 60, 68, 76, 84, 92, 100, 108, 116, 124] {
                piano.panic()
                _ = try render(1)
                port.push(0, 0x90, key, velocity)
                let signal = try render(84)
                expect(
                    signal.isFinite && signal > 0.000001 && signal < 1,
                    "Salamander key \(key) velocity \(velocity), peak \(signal)")
                cases += 1
            }
        }
        piano.panic()
        print("Salamander key and velocity checks:", cases)
    }
    if piano.grand != nil {
        var cases = 0
        for pedal: UInt8 in [0, 127] {
            for key: UInt8 in 21...108 {
                var lastEnergy = 0.0
                for velocity: UInt8 in [28, 50, 75, 115] {
                    piano.panic()
                    port.push(0, 0xb0, 64, pedal)
                    port.push(0, 0x90, key, velocity)
                    var energy = 0.0
                    var stereo = false
                    for _ in 0..<100 {
                        let level = try render(1)
                        expect(level < 1, "peak")
                        for j in 0..<64 {
                            let left = buffer.floatChannelData![0][j]
                            let right = buffer.floatChannelData![1][j]
                            if abs(left - right) > 0.00001 { stereo = true }
                            energy += Double(left * left + right * right)
                        }
                    }
                    expect(
                        stereo && energy.isFinite && energy > lastEnergy,
                        "stereo dynamics \(pedal) \(key) \(velocity)")
                    lastEnergy = energy
                    cases += 1
                }
            }
        }
        piano.panic()
        port.push(0, 0x90, 60, 100)
        _ = try render(2280)
        let sustained = try render(100)
        expect(sustained > 0.00001, "shared decay after 3 seconds")
        piano.panic()
        print("Steinway stereo dynamics:", cases, "cases OK, tail peak:", sustained)
    }
    if CommandLine.arguments.contains("--stress") && bank.isEmpty {
        let start = clockTime()
        piano.mix(volume: 0.8, room: 0.2)
        var maxPeak: Float = 0
        for second in 0..<1800 {
            port.push(0, 0xb0, 64, 127)
            for key: UInt8 in [36, 43, 48, 52, 55, 60, 64, 67, 72, 76] {
                port.push(0, 0x90, key, UInt8(38 + second % 90))
            }
            let attackPeak = try render(100)
            maxPeak = max(maxPeak, attackPeak)
            expect(attackPeak > 0.0001 && attackPeak.isFinite, "active polyphonic signal")
            for key: UInt8 in [36, 43, 48, 52, 55, 60, 64, 67, 72, 76] {
                port.push(0, 0x80, key, 0)
            }
            _ = try render(400)
            port.push(0, 0xb0, 64, 0)
            _ = try render(250)
        }
        print("1800 seconds offline at 48 kHz / 64 frames, peak", maxPeak, "elapsed", clockTime() - start)
        expect(maxPeak < 1, "default gain clipping")
    }

}

func geometry() {
    expect(Key.all.count == 88 && Key.all.filter { !$0.black }.count == 52, "88 keys")
    for key in Key.all {
        expect(Key.hit(CGFloat(key.x) / 1920, 0.2) == key.note, "keyboard geometry")
    }
    for size in [
        CGSize(width: 2560, height: 1600), CGSize(width: 3440, height: 1440), CGSize(width: 1024, height: 768),
    ] {
        let layout = StageLayout(size)
        for k in Key.all {
            let x = CGFloat(k.x) / 1920 * size.width
            let y = size.height * layout.baseline / layout.height * (k.black ? 0.78 : 0.25)
            for flipped in [false, true] {
                let hit = layout.keyPoint(
                    CGPoint(x: x, y: flipped ? size.height - y : y), in: CGRect(origin: .zero, size: size),
                    flipped: flipped)
                expect(hit.flatMap { Key.hit($0.x, $0.y) } == k.note, "resize hit test")
            }
        }
    }
    let scene = Performance()
    scene.showing = true
    scene.advance(0, history: 3.3)
    for i in 0..<120 {
        let time = Double(i) / 60
        if i % 6 == 0 {
            scene.apply(Strike(time: 0, status: 0x90, key: 60, value: 124), at: time)
            scene.apply(Strike(time: 0, status: 0x80, key: 60, value: 0), at: time + 0.02)
        }
        scene.advance(time, history: 3.3)
    }
    expect(scene.energy > 0.65, "adaptive color response")
    for i in 120..<600 { scene.advance(Double(i) / 60, history: 3.3) }
    expect(scene.energy < 0.05 && scene.notes.isEmpty, "return to idle")
    var look = Look()
    let saved = try! JSONEncoder().encode(look)
    let restored = try! JSONDecoder().decode(Look.self, from: saved)
    expect(restored.guides == .off, "legacy guide setting")
    look.guides = .split
    let nextLook = try! JSONDecoder().decode(Look.self, from: JSONEncoder().encode(look))
    expect(nextLook.guides == .split, "save guide selection")
    look.mode = .cycle
    let first = look.colors(time: 0, energy: 0)
    let next = look.colors(time: look.cycle, energy: 0)
    expect(simd_distance(first.0, next.0) < 0.001, "palette loop")
    print("88 keys / adaptive palette / cycle OK")
}

events()
geometry()
if CommandLine.arguments.contains("--hardware") {
    try audio()
    if Steinway.installed && Piano.salamander != nil { try audio(Piano.steinwayID) }
    if Steinway.installed || Piano.salamander != nil { try audio(Piano.standard) }

}

func graphics() throws {
    let studio = Studio()
    // Preferences are read-only during tests.
    let s = studio.performance
    s.showing = true
    let gpu = MTLCreateSystemDefaultDevice()!
    let renderer = try Stage(studio, device: gpu, shader: URL(fileURLWithPath: "Sources/Stage.metal"))
    let desc = MTLTextureDescriptor.texture2DDescriptor(
        pixelFormat: .bgra8Unorm_srgb, width: 1920, height: 1080, mipmapped: false)
    desc.usage = [.renderTarget]
    desc.storageMode = .shared
    let target = gpu.makeTexture(descriptor: desc)!
    let now = clockTime()
    func scan(_ mode: Guides) throws -> [UInt8] {
        var look = Look()
        look.guides = mode
        let cmd = renderer.render(to: target, time: now, look: look)!
        cmd.waitUntilCompleted()
        if let error = cmd.error { throw error }
        var row = [UInt8](repeating: 0, count: 7680)
        target.getBytes(&row, bytesPerRow: 7680, from: MTLRegionMake2D(0, 475, 1920, 1), mipmapLevel: 0)
        return row
    }
    let blank = try scan(.off)
    for mode in [Guides.octave, .split] {
        let row = try scan(mode)
        var marked = Set<Int>()
        for x in 0..<1920 where row[x * 4] != blank[x * 4] {
            let white = (Double(x) + 0.5) * 52 / 1920
            expect(abs(white - white.rounded()) < 0.03, "guide width")
            marked.insert(Int(white.rounded()))
        }
        let expected = Set(
            Key.all.filter { $0.note % 12 == 0 || (mode == .split && $0.note % 12 == 5) }
                .map { Int(($0.x * 52 / 1920 - 0.5).rounded()) })
        expect(marked == expected, "C/F guides: \(marked) / \(expected)")
        print("Guide lines:", marked.count, "OK")
    }
    for i in 0..<28 {
        let n = UInt8(33 + (i * 31 + i * i * 5) % 50)
        let at = now - Double(27 - i) * 0.115
        s.apply(Strike(time: 0, status: 0x90, key: n, value: UInt8(50 + i * 23 % 77)), at: at)
        if i < 24 { s.apply(Strike(time: 0, status: 0x80, key: n, value: 0), at: at + 0.24) }
    }
    let start = clockTime()
    var durations = [Double]()
    for i in 0..<90 {
        let cmd = renderer.render(to: target, time: now + Double(i) / 600, look: Look())!
        cmd.waitUntilCompleted()
        if let error = cmd.error { throw error }
        durations.append((cmd.gpuEndTime - cmd.gpuStartTime) * 1000)
    }
    print("90 frames (1080p), elapsed", clockTime() - start, "GPU median ms", durations.sorted()[45])
    for (width, height) in [(1920, 1080), (2560, 1600), (3440, 1440), (1024, 768)] {
        desc.width = width
        desc.height = height
        let output = gpu.makeTexture(descriptor: desc)!
        var look = Look()
        if width == 2560 { look.guides = .split }
        let cmd = renderer.render(to: output, time: now + 0.15, look: look)!
        cmd.waitUntilCompleted()
        if let error = cmd.error { throw error }
        let strideBytes = width * 4
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bitmapFormat: [],
            bytesPerRow: strideBytes, bitsPerPixel: 32)!
        output.getBytes(
            bitmap.bitmapData!, bytesPerRow: strideBytes, from: MTLRegionMake2D(0, 0, width, height),
            mipmapLevel: 0)
        let pixels = bitmap.bitmapData!
        for row in [1, height / 2, height - 2] {
            for col in [1, width / 2, width - 2] {
                let offset = row * strideBytes + col * 4
                expect(
                    pixels[offset] > 0 || pixels[offset + 1] > 0 || pixels[offset + 2] > 0,
                    "letterbox: \(width) × \(height)")
            }
        }
        if width == 1920 || width == 2560 {
            for p in stride(from: 0, to: strideBytes * height, by: 4) {
                let b = pixels[p]
                pixels[p] = pixels[p + 2]
                pixels[p + 2] = b
            }
            let path = width == 1920 ? ".build/frame.png" : ".build/fullscreen.png"
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
        }
        print("Full frame", width, height, "OK")
    }
}
if CommandLine.arguments.contains("--hardware") {
    do { try graphics() } catch {
        print(error)
        exit(1)
    }
}

func virtualPort() throws {
    var client: MIDIClientRef = 0
    try check(MIDIClientCreateWithBlock("PianoFX Test" as CFString, &client, nil), "MIDIClient")
    defer { MIDIClientDispose(client) }
    var src: MIDIEndpointRef = 0
    try check(MIDISourceCreateWithProtocol(client, "PianoFX Loopback" as CFString, ._1_0, &src), "source")
    defer { MIDIEndpointDispose(src) }
    MIDIObjectSetIntegerProperty(src, kMIDIPropertyPrivate, 1)
    let scene = Performance()
    let feed = Feed(Touch(), send: nil)
    try feed.connect(client, Input(id: src, uid: 0, name: "Test"))
    defer { feed.close() }
    var latencies = [Double]()
    for _ in 0..<500 {
        let start = mach_absolute_time()
        var packet = MIDIEventList()
        let status = withUnsafeMutablePointer(to: &packet) { list in
            let ptr = MIDIEventListInit(list, ._1_0)
            let data: [UInt32] = [0x2090_3c40, 0x2080_3c00]
            _ = MIDIEventListAdd(list, MemoryLayout<MIDIEventList>.size, ptr, start, data.count, data)
            return MIDIReceivedEventList(src, list)
        }
        try check(status, "MIDIReceivedEventList")
        while scene.last?.time != start && clockTime() - AVAudioTime.seconds(forHostTime: start) < 0.25 {
            feed.drain(into: scene)
            if scene.last?.time != start { Thread.sleep(forTimeInterval: 0.0001) }
        }
        expect(scene.last?.time == start && scene.notes.isEmpty, "CoreMIDI loopback")
        latencies.append(AVAudioTime.seconds(forHostTime: mach_absolute_time() - start) * 1000)
    }
    print("500 virtual MIDI on/off pairs delivered. Input + test polling p95 ms:", latencies.sorted()[474])
}
if CommandLine.arguments.contains("--hardware") { try virtualPort() }
