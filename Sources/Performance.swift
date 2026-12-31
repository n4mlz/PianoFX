import AVFoundation

func clockTime() -> Double { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }

struct Note {
    let id: Int
    let key: Int
    let channel: Int
    let velocity: Float
    let start: Double
    var up = Double.infinity
    var damp = Double.infinity
}

final class Performance {
    private(set) var notes: [Note] = []
    private(set) var sustain = Set<Int>()
    private(set) var last: Strike?
    private(set) var serial = 0
    private var groups: [(time: Double, force: Double)] = []
    private(set) var energy = 0.0
    private var previous: Double?
    var showing = false {
        didSet {
            if !showing {
                notes.removeAll { $0.damp.isFinite }
                groups.removeAll()
                previous = nil
                energy = 0
            }
        }
    }

    func clear() {
        notes.removeAll(keepingCapacity: true)
        sustain.removeAll()
        groups.removeAll()
        previous = nil
        energy = 0
        last = nil
    }

    func apply(_ event: Strike, at t: Double) {
        let ch = event.channel
        let key = Int(event.key)
        switch event.kind {
        case 0x90:
            serial &+= 1
            last = event
            let force = Double(event.value) / 127
            if showing {
                if let recent = groups.last, t - recent.time < 0.045 {
                    groups[groups.count - 1].force = max(recent.force, force)
                } else {
                    groups.append((t, force))
                }
            }
            if notes.count >= 4096 { notes.removeFirst() }
            notes.append(Note(id: serial, key: key, channel: ch, velocity: Float(force), start: t))
        case 0x80:
            if let i = notes.firstIndex(where: { $0.channel == ch && $0.key == key && !$0.up.isFinite }) {
                notes[i].up = t
                if !sustain.contains(ch) { notes[i].damp = t }
            }
        case 0xb0:
            if key == 64 && event.value >= 64 {
                sustain.insert(ch)
                return
            }
            if key != 123 { sustain.remove(ch) }
            for i in notes.indices where notes[i].channel == ch {
                if key == 120 || key == 123 { notes[i].up = min(notes[i].up, t) }
                if notes[i].up.isFinite && !sustain.contains(ch) { notes[i].damp = min(notes[i].damp, t) }
            }
        default: return
        }
        if !showing { notes.removeAll { $0.damp.isFinite } }
    }

    func advance(_ now: Double, history: Double) {
        notes.removeAll { now - $0.up > max(2, history) && now - $0.damp > 0.6 }
        groups.removeAll { now - $0.time > 2 }
        let strength = groups.reduce(0) { $0 + $1.force } / Double(max(1, groups.count))
        let target = min(1, max(0, (strength - 0.25) * 0.92) + min(0.4, Double(groups.count) * 0.028))
        let step = max(0, min(0.25, now - (previous ?? now)))
        energy += (target - energy) * (1 - exp(-step / (target > energy ? 1.0 : 1.8)))
        previous = now
    }
}
