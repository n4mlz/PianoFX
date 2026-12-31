import AVFoundation
import AppKit
import CoreMIDI
import Observation

enum Palette: String, Codable, CaseIterable {
    case fixed = "グラデーション"
    case cycle = "時間で変化"
    case reactive = "演奏に反応"
}

enum Guides: Int, Codable {
    case off, octave, split
}

struct Look: Codable {
    // Earlier preference files have no guide setting.
    private var guideMode: Guides?
    var guides: Guides {
        get { guideMode ?? .off }
        set { guideMode = newValue }
    }
    var mode = Palette.fixed
    var base = SIMD3<Float>(0.23, 0.82, 1)
    var top = SIMD3<Float>(0.68, 0.36, 1)
    var history = 3.3
    var cycle = 60.0
    var bloom = 0.65
    var sparks = 0.68
}

struct Preferences: Codable {
    var lastInput: Int32?
    var output = ""
    var profiles: [String: Touch] = [:]
    var look = Look()
    var volume = 0.66
    var room = 0.16
    var muted = false
}

@Observable final class Studio {
    var prefs: Preferences {
        didSet {
            if let data = try? JSONEncoder().encode(prefs) { UserDefaults.standard.set(data, forKey: "studio") }
            if prefs.muted != oldValue.muted || prefs.volume != oldValue.volume || prefs.room != oldValue.room {
                updateMix()
            }
        }
    }
    private(set) var inputs: [Input] = []
    private(set) var input: Input?
    private(set) var outputs: [Output] = []
    private(set) var output: Output?
    private(set) var keys = Set<Int>()
    private(set) var pedal = false
    private(set) var lastNote = ""
    private(set) var ready = false
    var mutedForSafety = false
    var warning = ""
    private(set) var instrumentName = "音源停止中"
    var midiError = ""
    var stageError = ""
    var stageOpen = false
    var bufferStatus = ""
    let performance = Performance()
    @ObservationIgnored private var client: MIDIClientRef = 0
    @ObservationIgnored private var feed: Feed?
    @ObservationIgnored private var piano: Piano?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var notifications: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var lastPoll = 0.0
    @ObservationIgnored private var buffer = BufferSetting()
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var dragNote: Int?
    @ObservationIgnored private var wasDefault: AudioDeviceID = 0
    @ObservationIgnored private var sleep = false
    @ObservationIgnored private var lastSerial = 0

    init() {
        prefs =
            UserDefaults.standard.data(forKey: "studio").flatMap {
                try? JSONDecoder().decode(Preferences.self, from: $0)
            } ?? Preferences()
    }

    private var profileID: String { input.map { String($0.uid) } ?? "local" }
    var touch: Touch { prefs.profiles[profileID] ?? Touch() }

    func configure(_ new: Touch) {
        let old = touch
        prefs.profiles[profileID] = new
        if old.bank != new.bank || old.program != new.program { rebuild() } else { panic() }
    }

    func start() {
        stopped = false
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep], reason: "PianoFX live MIDI")
        let status = MIDIClientCreateWithBlock("PianoFX" as CFString, &client) { [weak self] notification in
            if notification.pointee.messageID != .msgIOError {
                DispatchQueue.main.async { self?.refreshInputs() }
            }
        }
        if status != 0 { midiError = "CoreMIDI を開始できません（\(status)）" }
        inputs = Input.list()
        input = inputs.first { $0.uid == prefs.lastInput } ?? (inputs.count == 1 ? inputs[0] : nil)
        outputs = Output.list()
        wasDefault = Output.current
        output = outputs.first { $0.uid == prefs.output } ?? outputs.first { $0.id == wasDefault }
        if !prefs.output.isEmpty && output?.uid != prefs.output { mutedForSafety = true }
        rebuild()

        let workspace = NSWorkspace.shared.notificationCenter
        func observe(
            _ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping (Notification) -> Void
        ) {
            let token = center.addObserver(forName: name, object: nil, queue: nil) { notification in
                if Thread.isMainThread {
                    handler(notification)
                } else {
                    DispatchQueue.main.async { handler(notification) }
                }
            }
            notifications.append((center, token))
        }
        observe(workspace, NSWorkspace.willSleepNotification) { [weak self] _ in
            self?.sleep = true
            self?.closeAudio()
        }
        observe(workspace, NSWorkspace.didWakeNotification) { [weak self] _ in
            guard let self else { return }
            sleep = false
            pollAudio()
            if piano == nil { rebuild() }
        }
        observe(.default, .AVAudioEngineConfigurationChange) { [weak self] note in
            guard let self, let engine = note.object as? AVAudioEngine, engine === piano?.engine else { return }
            DispatchQueue.main.async { [weak self, weak engine] in
                guard let self, let engine, engine === self.piano?.engine else { return }
                self.pollAudio()
                if !engine.isRunning && engine === self.piano?.engine { self.rebuild() }
            }
        }
        let tick = Timer(timeInterval: 1 / 30, repeats: true) { [weak self] _ in
            guard let self, !self.sleep else { return }
            self.drain()
            let now = clockTime()
            if now - self.lastPoll > 1 {
                self.lastPoll = now
                self.pollAudio()
            }
        }
        timer = tick
        RunLoop.main.add(tick, forMode: .common)
    }

    func stop() {
        stopped = true
        timer?.invalidate()
        for (center, token) in notifications { center.removeObserver(token) }
        notifications.removeAll()
        closeAudio()
        if client != 0 {
            MIDIClientDispose(client)
            client = 0
        }
        restoreBuffer()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }

    private func refreshInputs() {
        guard !stopped else { return }
        let found = Input.list()
        if found == inputs { return }
        inputs = found
        if let input, found.contains(input) { return }
        let next = found.first { $0.uid == prefs.lastInput } ?? (found.count == 1 ? found[0] : nil)
        select(next)
    }

    func select(_ next: Input?) {
        let old = touch
        input = next
        if let next { prefs.lastInput = next.uid }
        if old.bank == touch.bank && old.program == touch.program { panic() } else { rebuild() }
    }

    private func pollAudio() {
        let devices = Output.list()
        if devices != outputs { outputs = devices }
        let system = Output.current
        let requested =
            prefs.output.isEmpty ? devices.first { $0.id == system } : devices.first { $0.uid == prefs.output }
        let target = requested ?? devices.first { $0.id == system }
        let changed = target?.id != output?.id || target?.uid != output?.uid
        let formatChanged = target?.rate != output?.rate
        let lostDefault = prefs.output.isEmpty && system != wasDefault && output?.id == wasDefault
        wasDefault = system
        let rerouted = piano.map { $0.engine.outputNode.auAudioUnit.deviceID != target?.id } ?? false
        if changed || formatChanged || lostDefault || rerouted {
            if changed || lostDefault { mutedForSafety = true }
            closeAudio()
            if changed { restoreBuffer() }
            output = target
            rebuild()
        } else if output != target {
            output = target
        }
    }

    func chooseOutput(_ uid: String) {
        closeAudio()
        restoreBuffer()
        bufferStatus = ""
        prefs.output = uid
        output = outputs.first { uid.isEmpty ? $0.id == Output.current : $0.uid == uid }
        mutedForSafety = false
        rebuild()
    }

    func resume() {
        if !prefs.output.isEmpty && prefs.output != output?.uid { prefs.output = "" }
        mutedForSafety = false
        updateMix()
    }

    func setBuffer(_ frames: UInt32) {
        guard let output else { return }
        bufferStatus = ""
        do {
            if frames == 0 { try buffer.restore() } else { try buffer.apply(frames, to: output) }
            pollAudio()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.output?.id == output.id else { return }
                self.pollAudio()
                if frames > 0 && self.output?.frames != frames {
                    self.bufferStatus = "指定値を適用できませんでした。現在値をご確認ください。"
                }
            }
        } catch { bufferStatus = error.localizedDescription }
    }

    private func restoreBuffer() {
        do { try buffer.restore() } catch { warning = error.localizedDescription }
    }

    private func closeAudio() {
        feed?.close()
        feed = nil
        piano?.stop()
        piano = nil
        instrumentName = "音源停止中"
        ready = false
        resetVisuals()
    }

    func rebuild() {
        closeAudio()
        guard !stopped, !sleep else { return }
        do {
            piano = try Piano(output: output, touch: touch)
            instrumentName = piano?.instrumentName ?? "音源停止中"
            warning = piano?.fallback ?? ""
            updateMix()
            ready = true
        } catch { warning = error.localizedDescription }
        connect()
    }

    private func updateMix() {
        piano?.mix(volume: mutedForSafety || prefs.muted ? 0 : Float(prefs.volume), room: Float(prefs.room))
    }

    private func connect() {
        guard client != 0, !sleep, !stopped else { return }
        midiError = ""
        guard let input else { return }
        let new = Feed(touch, send: piano?.send)
        do {
            try new.connect(client, input)
            feed = new
        } catch { midiError = error.localizedDescription }
    }

    func panic() {
        feed?.close()
        feed = nil
        piano?.panic()
        resetVisuals()
        connect()
    }

    private func resetVisuals() {
        dragNote = nil
        performance.clear()
        keys.removeAll()
        pedal = false
        lastNote = ""
        lastSerial = performance.serial
    }

    func drain() {
        feed?.drain(into: performance)
        if performance.notes.isEmpty && keys.isEmpty && performance.sustain.isEmpty && !pedal
            && lastSerial == performance.serial
        {
            return
        }
        let current = Set(performance.notes.lazy.filter { !$0.up.isFinite }.map(\.key))
        if keys != current { keys = current }
        let down = !performance.sustain.isEmpty
        if pedal != down { pedal = down }
        if lastSerial != performance.serial, let note = performance.last {
            lastSerial = performance.serial
            let names = ["C", "C♯", "D", "D♯", "E", "F", "F♯", "G", "G♯", "A", "A♯", "B"]
            let name = "\(names[Int(note.key)%12])\(Int(note.key)/12-1)  ·  \(note.value)"
            if lastNote != name { lastNote = name }
        }
    }

    func audition(_ note: Int?, velocity: UInt8 = 85) {
        guard dragNote != note else { return }
        func trigger(_ n: Int, _ level: UInt8) {
            let e = Strike(
                time: mach_absolute_time(), status: level == 0 ? 0x8f : 0x9f, key: UInt8(n), value: level)
            e.play(piano?.send)
            performance.apply(e, at: clockTime())
        }
        if let old = dragNote { trigger(old, 0) }
        if let note { trigger(note, velocity) }
        dragNote = note
        drain()
    }
}
