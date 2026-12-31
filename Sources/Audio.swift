import AVFoundation
import CoreAudio

private func read<T>(
    _ id: AudioObjectID, _ field: AudioObjectPropertySelector,
    _ value: T, output: Bool = false
) -> T {
    var address = AudioObjectPropertyAddress(
        mSelector: field, mScope: output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
        mElement: 0)
    var result = value
    var size = UInt32(MemoryLayout<T>.size)
    let status = withUnsafeMutableBytes(of: &result) {
        AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!)
    }
    return status == noErr ? result : value
}

private func ids(_ id: AudioObjectID, _ field: AudioObjectPropertySelector, output: Bool = false) -> [UInt32] {
    var address = AudioObjectPropertyAddress(
        mSelector: field, mScope: output ? kAudioObjectPropertyScopeOutput : kAudioObjectPropertyScopeGlobal,
        mElement: 0)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == 0, size > 0 else { return [] }
    var values = [UInt32](repeating: 0, count: Int(size) / 4)
    guard
        values.withUnsafeMutableBytes({ AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0.baseAddress!) })
            == 0
    else { return [] }
    return Array(values.prefix(Int(size) / 4))
}

struct Output: Identifiable, Equatable {
    let id: AudioDeviceID
    let name: String
    let uid: String
    let rate: Double
    let frames: UInt32
    let latency: Double
    let bluetooth: Bool
    static var current: AudioDeviceID { read(1, kAudioHardwarePropertyDefaultOutputDevice, UInt32(0)) }

    static func list() -> [Output] {
        ids(1, kAudioHardwarePropertyDevices).compactMap { id in
            let streams = ids(id, kAudioDevicePropertyStreams, output: true)
            let rate = read(id, kAudioDevicePropertyNominalSampleRate, 0.0)
            guard rate > 0, !streams.isEmpty, read(id, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 0 else {
                return nil
            }
            func string(_ field: AudioObjectPropertySelector) -> String {
                read(id, field, Optional<Unmanaged<CFString>>.none)?.takeRetainedValue() as String? ?? String(id)
            }
            let base = read(id, kAudioDevicePropertyLatency, UInt32(0), output: true)
            let extra = streams.map { read($0, kAudioStreamPropertyLatency, UInt32(0)) }.max() ?? 0
            let transport = read(id, kAudioDevicePropertyTransportType, UInt32(0))
            return Output(
                id: id, name: string(kAudioObjectPropertyName), uid: string(kAudioDevicePropertyDeviceUID),
                rate: rate, frames: read(id, kAudioDevicePropertyBufferFrameSize, UInt32(0)),
                latency: Double(base + extra) * 1000 / rate,
                bluetooth: [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE].contains(
                    transport))
        }
    }
}

// Buffer size is a shared HAL property. Only restore our own last change.
final class BufferSetting {
    private var saved: (id: AudioDeviceID, uid: String, before: UInt32, after: UInt32)?

    private func write(_ id: AudioDeviceID, _ frames: UInt32) throws {
        var a = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyBufferFrameSize,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        let range = read(id, kAudioDevicePropertyBufferFrameSizeRange, AudioValueRange())
        var writable: DarwinBoolean = false
        guard (range.mMinimum...range.mMaximum).contains(Double(frames)),
            AudioObjectIsPropertySettable(id, &a, &writable) == 0, writable.boolValue
        else {
            throw Problem("この出力では \(frames) frames を指定できません")
        }
        var size = frames
        try check(AudioObjectSetPropertyData(id, &a, 0, nil, 4, &size), "バッファを変更できません")
    }

    func apply(_ frames: UInt32, to output: Output) throws {
        let old = read(output.id, kAudioDevicePropertyBufferFrameSize, UInt32(0))
        guard old > 0, old != frames else { return }
        try write(output.id, frames)
        let before = saved?.id == output.id && saved?.after == old ? saved!.before : old
        saved = (output.id, output.uid, before, frames)
    }

    func restore() throws {
        guard let s = saved else { return }
        if Output.list().contains(where: { $0.id == s.id && $0.uid == s.uid && $0.frames == s.after }) {
            try write(s.id, s.before)
        }
        saved = nil
    }
}

final class Piano {
    let engine = AVAudioEngine()
    private var samplers = [AVAudioUnitSampler]()
    private(set) var grand: Steinway?
    private let reverb = AVAudioUnitReverb()
    private let wet = AVAudioMixerNode()
    private(set) var send: AUScheduleMIDIEventBlock?
    private(set) var fallback: String?
    static let steinwayID = "pianofx:steinway"
    static let salamander: [String]? = {
        let paths = ["Low", "High"].compactMap { side -> String? in
            let name = "Salamander-" + side
            if let bundled = Bundle.main.path(forResource: name, ofType: "sf2") { return bundled }
            guard Bundle.main.bundleIdentifier == nil else { return nil }
            let path = URL(fileURLWithPath: ".build/" + name + ".sf2").path
            return FileManager.default.isReadableFile(atPath: path) ? path : nil
        }
        return paths.count == 2 ? paths : nil
    }()
    private(set) var instrumentName = "Grand Piano（macOS）"
    static let standard = "/System/Library/Components/CoreAudio.component/Contents/Resources/gs_instruments.dls"

    init(output: Output?, touch: Touch, offline: Bool = false) throws {
        if offline {
            try engine.enableManualRenderingMode(
                .offline, format: AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!,
                maximumFrameCount: 512)
        } else {
            guard let output else { throw Problem("音声出力がありません") }
            let unit = engine.outputNode.auAudioUnit
            if unit.deviceID != output.id { try unit.setDeviceID(output.id) }
            let hw = engine.outputNode.outputFormat(forBus: 0)
            guard hw.channelCount > 0, hw.sampleRate > 0 else { throw Problem("音声出力を初期化できません") }
        }

        let mixer = engine.mainMixerNode
        let rate = offline ? 48000 : engine.outputNode.outputFormat(forBus: 0).sampleRate
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let automatic = touch.bank.isEmpty
        let wantsSteinway = touch.bank == Self.steinwayID || (automatic && Self.salamander == nil)
        if wantsSteinway && Steinway.installed {
            do { grand = try Steinway(rate: rate) } catch {
                fallback = "Steinway を開けないため macOS 音源を使用中です。\(error.localizedDescription)"
            }
        }
        let source: AVAudioNode
        if let grand {
            instrumentName = "Steinway Grand"
            source = AVAudioSourceNode(format: format) { _, _, frames, list in
                grand.render(Int(frames), list)
            }
            send = { _, _, length, bytes in
                if length == 3 { grand.enqueue(bytes) }
            }
        } else {
            source = AVAudioMixerNode()
        }
        engine.attach(source)
        engine.attach(reverb)
        engine.attach(wet)
        reverb.loadFactoryPreset(.mediumHall)
        reverb.wetDryMix = 100
        engine.connect(
            source,
            to: [
                AVAudioConnectionPoint(node: mixer, bus: 0),
                AVAudioConnectionPoint(node: reverb, bus: 0),
            ], fromBus: 0, format: format)
        engine.connect(reverb, to: wet, format: format)
        engine.connect(wet, to: mixer, fromBus: 0, toBus: 1, format: format)
        mixer.outputVolume = 0
        if grand == nil {
            let external = !automatic && !wantsSteinway
            let paths = external ? [touch.bank] : automatic ? Self.salamander ?? [Self.standard] : [Self.standard]
            func load(_ paths: [String], program: Int) throws {
                for (bus, path) in paths.enumerated() {
                    guard FileManager.default.isReadableFile(atPath: path), (0...127).contains(program) else {
                        throw Problem("音源ファイルまたはプログラム番号を確認してください")
                    }
                    let sampler = AVAudioUnitSampler()
                    samplers.append(sampler)
                    engine.attach(sampler)
                    engine.connect(sampler, to: source, fromBus: 0, toBus: bus, format: format)
                    try sampler.loadSoundBankInstrument(
                        at: URL(fileURLWithPath: path), program: UInt8(program),
                        bankMSB: UInt8(kAUSampler_DefaultMelodicBankMSB), bankLSB: 0)
                }
            }
            do {
                try load(paths, program: external ? touch.program : 0)
                if paths.count == 2 {
                    instrumentName = "Salamander · Yamaha C5"
                } else if paths[0] != Self.standard {
                    instrumentName = URL(fileURLWithPath: paths[0]).lastPathComponent
                }
            } catch {
                if paths == [Self.standard] { throw error }
                for sampler in samplers { engine.detach(sampler) }
                samplers.removeAll()
                fallback = "指定音源を開けないため macOS 音源を使用中です。\(error.localizedDescription)"
                try load([Self.standard], program: 0)
            }
        }
        engine.prepare()
        try engine.start()
        if let low = samplers.first?.auAudioUnit.scheduleMIDIEventBlock {
            if samplers.count == 1 {
                send = low
            } else if let high = samplers[1].auAudioUnit.scheduleMIDIEventBlock {
                // One sampler loses zones past 512. Send controllers to both halves.
                send = { time, cable, count, data in
                    guard count >= 3 else { return }
                    let controller = data[0] & 0xf0 == 0xb0
                    if controller || data[1] < 65 { low(time, cable, count, data) }
                    if controller || data[1] >= 65 { high(time, cable, count, data) }
                }
            }
        }
        if send == nil {
            engine.stop()
            throw Problem("サンプラーが MIDI 入力に対応していません")
        }
    }

    func mix(volume: Float, room: Float) {
        wet.outputVolume = room
        engine.mainMixerNode.outputVolume = volume * 0.65
    }

    func panic() {
        grand?.panic()
        reverb.reset()
        for sampler in samplers {
            for channel in UInt8(0)..<16 {
                sampler.sendController(64, withValue: 0, onChannel: channel)
                sampler.sendController(120, withValue: 0, onChannel: channel)
                sampler.sendController(123, withValue: 0, onChannel: channel)
            }
            sampler.reset()
        }
    }

    func stop() {
        engine.mainMixerNode.outputVolume = 0
        engine.stop()
        engine.reset()
    }
}
