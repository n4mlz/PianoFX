import SwiftUI
import UniformTypeIdentifiers

private let ice = Color(red: 0.47, green: 0.86, blue: 1)
private let iris = Color(red: 0.67, green: 0.57, blue: 1)
private let frost = LinearGradient(colors: [ice, iris], startPoint: .leading, endPoint: .trailing)

private struct Keybed: View {
    let studio: Studio

    var body: some View {
        let keys = studio.keys
        Canvas { ctx, size in
            let factor = size.width / 1920
            for k in Key.layered {
                let width = CGFloat(k.width) * factor
                let rect = CGRect(
                    x: CGFloat(k.x) * factor - width / 2 + 0.45, y: 0,
                    width: width - 0.9, height: size.height * (k.black ? 0.62 : 1))
                let pressed = keys.contains(k.note)
                let colors: [Color] =
                    pressed
                    ? [ice, iris]
                    : k.black ? [.black, Color(white: 0.16)] : [Color(white: 0.54), Color(white: 0.94)]
                ctx.fill(
                    Path(roundedRect: rect, cornerRadius: 1.3),
                    with: .linearGradient(
                        Gradient(colors: colors),
                        startPoint: CGPoint(x: 0, y: 0), endPoint: CGPoint(x: 0, y: rect.height)))
            }
        }
        .frame(height: 62)
        .overlay(alignment: .top) { Rectangle().fill(frost).frame(height: 2) }
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay {
            GeometryReader { geo in
                Color.clear.contentShape(Rectangle()).gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { sample in
                            let y = max(0, min(1, sample.location.y / geo.size.height))
                            let key = Key.hit(sample.location.x / geo.size.width, y)
                            studio.audition(key, velocity: UInt8(40 + 75 * y))
                        }
                        .onEnded { _ in studio.audition(nil) })
            }
        }
        .help("クリックで試奏。鍵盤の手前ほど強く鳴ります")
        .accessibilityLabel("88 鍵の試奏用鍵盤")
        .onDisappear { studio.audition(nil) }
    }
}

private struct Level: View {
    let label: String
    @Binding var value: Double
    var range: ClosedRange<Double> = 0...1
    var suffix = "%"
    var body: some View {
        HStack(spacing: 12) {
            Text(label).frame(width: 90, alignment: .leading)
            Slider(value: $value, in: range).accessibilityLabel(label)
            Text(suffix == "%" ? "\(Int((100*value).rounded()))%" : String(format: "%.1f %@", value, suffix))
                .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                .frame(width: 61, alignment: .trailing)
        }
    }
}

struct Controls: View {
    @Bindable var studio: Studio
    var toggleStage: () -> Void
    @State private var tab = 0
    @State private var buffer = 64
    @State private var confirm = false

    private func field<T>(_ path: WritableKeyPath<Touch, T>) -> Binding<T> {
        Binding(
            get: { studio.touch[keyPath: path] },
            set: { value in
                var next = studio.touch
                next[keyPath: path] = value
                studio.configure(next)
            })
    }

    private func swatch(_ path: WritableKeyPath<Look, SIMD3<Float>>) -> Binding<Color> {
        Binding(
            get: {
                let c = studio.prefs.look[keyPath: path]
                return Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))
            },
            set: { color in
                guard let c = NSColor(color).usingColorSpace(.sRGB) else { return }
                studio.prefs.look[keyPath: path] = SIMD3(
                    Float(c.redComponent), Float(c.greenComponent), Float(c.blueComponent))
            })
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform").font(.system(size: 25, weight: .medium)).foregroundStyle(frost)
                .frame(width: 46, height: 46).background(
                    .white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
            VStack(alignment: .leading, spacing: 4) {
                Text("PianoFX").font(.system(size: 22, weight: .semibold, design: .rounded))
                HStack(spacing: 6) {
                    let ok =
                        studio.ready && !studio.mutedForSafety && !studio.prefs.muted && studio.midiError.isEmpty
                    Circle().fill(ok && studio.input != nil ? .mint : .orange).frame(width: 6, height: 6)
                    Text(
                        !studio.ready
                            ? "音源停止中"
                            : studio.prefs.muted || studio.mutedForSafety
                                ? "消音中" : !ok ? "設定を確認" : studio.input == nil ? "MIDI 接続待ち" : "演奏可能"
                    )
                    .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(action: toggleStage) {
                Label(
                    studio.stageOpen ? "映像を閉じる" : "映像を開く",
                    systemImage: studio.stageOpen ? "rectangle.slash" : "sparkles.tv"
                )
                .fontWeight(.medium).padding(.horizontal, 5)
            }.controlSize(.large).keyboardShortcut("v", modifiers: [.command, .shift])
        }
    }

    private var input: some View {
        HStack(spacing: 9) {
            Image(systemName: "pianokeys").foregroundStyle(ice)
            Picker(
                "MIDI 入力",
                selection: Binding(
                    get: { studio.input?.id ?? 0 },
                    set: { id in
                        studio.select(studio.inputs.first { $0.id == id })
                    })
            ) {
                Text(studio.inputs.isEmpty ? "MIDI 未接続" : "入力を選択").tag(UInt32(0))
                ForEach(studio.inputs) { Text($0.name).tag($0.id) }
            }.labelsHidden().frame(maxWidth: 260, alignment: .leading)
            Spacer()
            Text(studio.lastNote.isEmpty ? "—" : studio.lastNote).monospacedDigit()
            Text("PED").font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(studio.pedal ? ice : .secondary).padding(5)
                .background(.white.opacity(studio.pedal ? 0.14 : 0.04), in: RoundedRectangle(cornerRadius: 5))
        }.font(.callout)
    }

    private func selectBank(_ path: String) {
        var next = studio.touch
        next.bank = path
        next.program = 0
        studio.configure(next)
    }

    private var sound: some View {
        VStack(spacing: 14) {
            HStack {
                let path = studio.touch.bank
                let external = !path.isEmpty && path != Piano.standard && path != Piano.steinwayID
                Menu {
                    if Piano.salamander != nil {
                        Button("Salamander · Yamaha C5") { selectBank("") }
                    }
                    if Steinway.installed {
                        Button("Steinway Grand") { selectBank(Piano.steinwayID) }
                    }
                    Button("Grand Piano（macOS）") { selectBank(Piano.standard) }
                } label: {
                    Label(studio.instrumentName, systemImage: "music.note")
                        .lineLimit(1).truncationMode(.middle)
                }
                .frame(maxWidth: 220)
                Spacer()
                if external {
                    Stepper("No. \(studio.touch.program)", value: field(\.program), in: 0...127)
                }
                Button("SF2 を選択…") {
                    let dialog = NSOpenPanel()
                    dialog.allowedContentTypes = [UTType(filenameExtension: "sf2") ?? .data]
                    dialog.allowsMultipleSelection = false
                    dialog.begin { result in
                        if result == .OK, let url = dialog.url {
                            selectBank(url.path)
                        }
                    }
                }
            }
            Level(label: "音量", value: $studio.prefs.volume)
            Level(label: "リバーブ", value: $studio.prefs.room)
            Divider()
            HStack {
                Text("受信チャンネル")
                Spacer()
                Picker("受信チャンネル", selection: field(\.channel)) {
                    Text("すべて").tag(0)
                    ForEach(1...16, id: \.self) { Text("Ch \($0)").tag($0) }
                }.labelsHidden()
            }
            HStack {
                Picker("タッチ", selection: field(\.curve)) {
                    Text("軽い").tag(0.72)
                    Text("標準").tag(1.0)
                    Text("重い").tag(1.42)
                }.pickerStyle(.segmented)
                Spacer(minLength: 20)
                Toggle("ペダル反転", isOn: field(\.invert))
            }
            Text("音源・タッチ・チャンネル・ペダルは鍵盤ごとに記憶します。")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var audio: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("出力先", selection: Binding(get: { studio.prefs.output }, set: studio.chooseOutput)) {
                Text("システム既定").tag("")
                ForEach(studio.outputs) { Text($0.name).tag($0.uid) }
                if !studio.prefs.output.isEmpty
                    && !studio.outputs.contains(where: { $0.uid == studio.prefs.output })
                {
                    Text("未接続").tag(studio.prefs.output)
                }
            }
            if let o = studio.output {
                Text(o.name).fontWeight(.medium)
                HStack {
                    Text(String(format: "%.1f kHz", o.rate / 1000))
                    Spacer()
                    Text("\(o.frames) frames")
                    Spacer()
                    Text(String(format: "1 バッファ  %.2f ms", Double(o.frames) * 1000 / o.rate))
                }.font(.system(.body, design: .monospaced)).foregroundStyle(ice)
                Text(String(format: "出力経路の申告遅延  %.2f ms ・ 打鍵からの実測値ではありません", o.latency))
                    .font(.caption).foregroundStyle(.secondary)
                Divider()
                HStack {
                    Picker("バッファ", selection: $buffer) {
                        Text("変更前に戻す").tag(0)
                        ForEach([32, 64, 128, 256, 512], id: \.self) { Text("\($0) frames").tag($0) }
                    }
                    Button("適用…") { confirm = true }
                }
                Text(o.bluetooth ? "Bluetooth 出力は遅延が大きくなる場合があります。" : "有線出力では 64 から試し、音が途切れる場合は 128 に上げます。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !studio.bufferStatus.isEmpty { Text(studio.bufferStatus).font(.caption).foregroundStyle(.orange) }
            Button("音声を再起動", action: studio.rebuild)
        }.alert("出力のバッファを変更しますか？", isPresented: $confirm) {
            Button("適用") { studio.setBuffer(UInt32(buffer)) }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("他のアプリにも影響し、音が一時的に途切れる場合があります。通常終了時に元の値に戻します。")
        }
    }

    private var visual: some View {
        VStack(spacing: 12) {
            Picker("配色", selection: $studio.prefs.look.mode) {
                ForEach(Palette.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented)
            HStack {
                ColorPicker("鍵盤側", selection: swatch(\.base), supportsOpacity: false)
                Capsule().fill(
                    LinearGradient(
                        colors: [swatch(\.base).wrappedValue, swatch(\.top).wrappedValue], startPoint: .leading,
                        endPoint: .trailing)
                ).frame(height: 5)
                ColorPicker("上空", selection: swatch(\.top), supportsOpacity: false)
            }
            HStack {
                Text("縦の補助線").frame(width: 90, alignment: .leading)
                Picker("縦の補助線", selection: $studio.prefs.look.guides) {
                    Text("なし").tag(Guides.off)
                    Text("オクターブ").tag(Guides.octave)
                    Text("ドレミ／ファソラシ").tag(Guides.split)
                }.pickerStyle(.segmented).labelsHidden()
                    .help("オクターブはシとドの間、ドレミ／ファソラシはミとファの間にも線を表示します")
            }
            Level(label: "残る時間", value: $studio.prefs.look.history, range: 1.5...7, suffix: "秒")
            Level(label: "発光", value: $studio.prefs.look.bloom)
            Level(label: "火花", value: $studio.prefs.look.sparks)
            if studio.prefs.look.mode == .cycle {
                Level(label: "色の周期", value: $studio.prefs.look.cycle, range: 10...120, suffix: "秒")
            } else {
                Text(
                    studio.prefs.look.mode == .reactive
                        ? "打鍵の強さと密度に合わせ、基本色から暖色へゆっくり移ります。" : "すべての鍵盤で、下から上へ同じグラデーションを描きます。"
                )
                .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            header
            VStack(spacing: 10) {
                input
                Keybed(studio: studio)
            }
            Picker("設定", selection: $tab) {
                Text("ピアノ").tag(0)
                Text("オーディオ").tag(1)
                Text("映像").tag(2)
            }.labelsHidden().pickerStyle(.segmented)
            Group {
                switch tab {
                case 1: audio
                case 2: visual
                default: sound
                }
            }.frame(maxWidth: .infinity, minHeight: 230, alignment: .topLeading)
            if studio.mutedForSafety {
                HStack {
                    Text("出力の変更を検知して消音しました。")
                    Button("再開", action: studio.resume)
                }.foregroundStyle(.orange)
            }
            let message = [studio.warning, studio.midiError, studio.stageError].filter { !$0.isEmpty }.joined(
                separator: " ・ ")
            if !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.orange).lineLimit(3).help(message)
            }
            Divider()
            HStack {
                Button {
                    studio.prefs.muted.toggle()
                } label: {
                    Label(
                        studio.prefs.muted ? "消音を解除" : "消音",
                        systemImage: studio.prefs.muted ? "speaker.slash.fill" : "speaker.wave.2")
                }.keyboardShortcut("m", modifiers: [.command, .shift])
                Spacer()
                Button {
                    studio.panic()
                } label: {
                    Label("全音停止  ⌘.", systemImage: "stop.fill")
                }.help("すべての音と残響を止めます")
            }
        }
        .padding(24).frame(width: 548)
        .background(
            LinearGradient(
                colors: [
                    Color(red: 0.092, green: 0.116, blue: 0.18), Color(red: 0.06, green: 0.061, blue: 0.088),
                ], startPoint: .topLeading, endPoint: .bottomTrailing)
        )
        .preferredColorScheme(.dark)
        .tint(ice)
    }
}
