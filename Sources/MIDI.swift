import AVFoundation
import CoreMIDI
import Synchronization

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func check(_ status: OSStatus, _ action: String) throws {
    if status != noErr { throw Problem("\(action)（\(status)）") }
}

struct Input: Identifiable, Equatable {
    var id: MIDIEndpointRef
    var uid: Int32
    var name: String

    static func list() -> [Input] {
        (0..<MIDIGetNumberOfSources()).compactMap {
            let id = MIDIGetSource($0)
            var uid: Int32 = 0
            var offline: Int32 = 0
            var title: Unmanaged<CFString>?
            MIDIObjectGetIntegerProperty(id, kMIDIPropertyOffline, &offline)
            guard id != 0, offline == 0 else { return nil }
            MIDIObjectGetIntegerProperty(id, kMIDIPropertyUniqueID, &uid)
            MIDIObjectGetStringProperty(id, kMIDIPropertyDisplayName, &title)
            return Input(id: id, uid: uid, name: title?.takeRetainedValue() as String? ?? "MIDI \(id)")
        }
    }
}

struct Touch: Codable, Equatable {
    var channel = 0
    var curve = 1.0
    var invert = false
    var bank = ""
    var program = 0
}

struct Strike {
    var time: UInt64
    var status: UInt8
    var key: UInt8
    var value: UInt8
    var channel: Int { Int(status & 15) }
    var kind: UInt8 { status & 0xf0 }

    func play(_ send: AUScheduleMIDIEventBlock?) {
        var bytes = (status, key, value)
        withUnsafeBytes(of: &bytes) {
            send?(AUEventSampleTimeImmediate, 0, 3, $0.bindMemory(to: UInt8.self).baseAddress!)
        }
    }
}

// One source per port, one consumer on the main thread. No UI work before audio.
final class Feed: @unchecked Sendable {
    private let touch: Touch
    private let send: AUScheduleMIDIEventBlock?
    private let curve: [UInt8]
    private let read = Atomic(0), written = Atomic(0)
    private let events = UnsafeMutablePointer<Strike>.allocate(capacity: 4096)
    private let overflow = Atomic(false)
    private let accepting = Atomic(true)
    private let busy = Atomic(0)
    private var port: MIDIPortRef = 0

    init(_ settings: Touch, send: AUScheduleMIDIEventBlock?) {
        touch = settings
        self.send = send
        curve = (0...127).map { velocity in
            let level = pow(Double(velocity) / 127, settings.curve)
            return UInt8(max(1, min(127, (level * 127).rounded())))
        }
    }

    deinit { events.deallocate() }

    func connect(_ client: MIDIClientRef, _ input: Input) throws {
        try check(
            MIDIInputPortCreateWithProtocol(client, "PianoFX Input" as CFString, ._1_0, &port) {
                [self] list, _ in
                receive(list)
            }, "MIDI ポートを開けません")
        do {
            try check(MIDIPortConnectSource(port, input.id, nil), "MIDI 接続に失敗しました")
        } catch {
            close()
            throw error
        }
    }

    func close() {
        accepting.store(false, ordering: .sequentiallyConsistent)
        if port != 0 {
            MIDIPortDispose(port)
            port = 0
        }
        // Retire this generation before resetting its sampler.
        while busy.load(ordering: .sequentiallyConsistent) != 0 { Thread.sleep(forTimeInterval: 0.0001) }
    }

    func receive(_ list: UnsafePointer<MIDIEventList>) {
        busy.wrappingAdd(1, ordering: .sequentiallyConsistent)
        defer { busy.wrappingSubtract(1, ordering: .sequentiallyConsistent) }
        guard accepting.load(ordering: .sequentiallyConsistent) else { return }
        MIDIEventListForEachEvent(
            list,
            { raw, time, msg in
                guard msg.type.rawValue == 2, let raw else { return }
                let m = msg.channelVoice1
                let feed = Unmanaged<Feed>.fromOpaque(raw).takeUnretainedValue()
                let status = UInt8(m.status.rawValue) << 4 | m.channel
                let cc = status & 0xf0 == 0xb0
                feed.push(
                    time, status, cc ? m.controlChange.index : m.note.number,
                    cc ? m.controlChange.data : m.note.velocity)
            }, Unmanaged.passUnretained(self).toOpaque())
    }

    func push(_ time: UInt64, _ status: UInt8, _ key: UInt8, _ value: UInt8) {
        let channel = status & 15
        guard key < 128, value < 128, touch.channel == 0 || touch.channel == Int(channel) + 1 else { return }
        var event = Strike(time: time == 0 ? mach_absolute_time() : time, status: status, key: key, value: value)
        switch event.kind {
        case 0x90:
            if value == 0 { event.status = 0x80 | channel } else { event.value = curve[Int(value)] }
        case 0x80: break
        case 0xb0:
            if key == 64 {
                event.value = ((value >= 64) != touch.invert) ? 127 : 0
            } else if key != 120 && key != 123 && key != 121 {
                return
            }
        default: return
        }
        event.play(send)
        let idx = written.load(ordering: .relaxed)
        guard idx - read.load(ordering: .acquiring) < 4096 else {
            overflow.store(true, ordering: .releasing)
            return
        }
        events[idx & 4095] = event
        written.store(idx + 1, ordering: .releasing)
    }

    func drain(into scene: Performance) {
        let end = written.load(ordering: .acquiring)
        if overflow.exchange(false, ordering: .acquiringAndReleasing) {
            scene.clear()
        } else {
            for i in read.load(ordering: .relaxed)..<end {
                let e = events[i & 4095]
                scene.apply(e, at: AVAudioTime.seconds(forHostTime: e.time))
            }
        }
        read.store(end, ordering: .releasing)
    }
}
