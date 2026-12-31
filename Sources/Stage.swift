import AppKit
import MetalKit
import MetalPerformanceShaders

struct Key {
    let note: Int
    let x: Float
    let black: Bool
    var width: Float { (black ? 0.62 : 1) * 1920 / 52 }
    static let all: [Key] = {
        var white = 0
        return (21...108).map { n in
            let black = [1, 3, 6, 8, 10].contains(n % 12)
            let x = (Float(white) + (black ? 0 : 0.5)) * 1920 / 52
            if !black { white += 1 }
            return Key(note: n, x: x, black: black)
        }
    }()
    static let layered = all.filter { !$0.black } + all.filter { $0.black }
    static func hit(_ x: CGFloat, _ y: CGFloat) -> Int? {
        layered.last { k in (!k.black || y < 0.625) && abs(Float(x) * 1920 - k.x) <= k.width / 2 }?.note
    }
}

// Keep key spacing isotropic. Extra screen height belongs to the piano roll.
struct StageLayout {
    let height: CGFloat
    let baseline: CGFloat

    init(_ size: CGSize) {
        height = 1920 * size.height / max(1, size.width)
        baseline = min(176, height * 0.25)
    }

    func keyPoint(_ point: CGPoint, in bounds: CGRect, flipped: Bool) -> CGPoint? {
        guard bounds.width > 0, bounds.height > 0, baseline > 0 else { return nil }
        let x = (point.x - bounds.minX) / bounds.width
        let bottom = flipped ? bounds.maxY - point.y : point.y - bounds.minY
        let y = 1 - bottom / bounds.height * height / baseline
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        return CGPoint(x: x, y: y)
    }
}

private typealias V = SIMD4<Float>
private struct Sprite {
    let key: V
    let timing: V
    init(_ k: Key, _ force: Float, _ time: V = .zero) {
        key = V(k.x, k.width, k.black ? 1 : 0, force)
        timing = time
    }
}

extension Look {
    func colors(time: Double, energy: Double) -> (SIMD3<Float>, SIMD3<Float>) {
        switch mode {
        case .fixed: return (base, top)
        case .cycle:
            func shift(_ color: SIMD3<Float>) -> SIMD3<Float> {
                let c = NSColor(
                    srgbRed: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z), alpha: 1)
                let phase = (c.hueComponent + time / cycle).truncatingRemainder(dividingBy: 1)
                let rgb = NSColor(
                    hue: phase, saturation: c.saturationComponent, brightness: c.brightnessComponent, alpha: 1)
                return SIMD3(Float(rgb.redComponent), Float(rgb.greenComponent), Float(rgb.blueComponent))
            }
            return (shift(base), shift(top))
        case .reactive:
            let points: [(SIMD3<Float>, SIMD3<Float>)] = [
                (base, top), ([0.54, 0.37, 1], [0.97, 0.46, 0.84]),
                ([1, 0.23, 0.39], [1, 0.48, 0.18]), ([1, 0.71, 0.24], [1, 0.22, 0.07]),
            ]
            let a = min(1, max(0, energy)) * 3
            let i = min(2, Int(a))
            let u = Float(a - Double(i))
            let l = points[i]
            let r = points[i + 1]
            return (l.0 + (r.0 - l.0) * u, l.1 + (r.1 - l.1) * u)
        }
    }
}

final class Stage: NSObject, MTKViewDelegate {
    private let device: MTLDevice
    private let queue: MTLCommandQueue
    private let opaque, additive, extract, finish: MTLRenderPipelineState
    private let blur: MPSImageGaussianBlur
    private var scene, small, glow: MTLTexture?
    private let studio: Studio
    private let origin = clockTime()
    private var active = [Float](repeating: 0, count: 88)
    private var keyboard: [Sprite] = [], bars: [Sprite] = [], lights: [Sprite] = [], sparks: [Sprite] = []

    init(_ studio: Studio, device: MTLDevice, shader: URL) throws {
        self.studio = studio
        self.device = device
        guard let queue = device.makeCommandQueue() else { throw Problem("Metal コマンドキューを作成できません") }
        self.queue = queue
        let library = try device.makeLibrary(source: String(contentsOf: shader, encoding: .utf8), options: nil)
        func pipeline(_ vertex: String, _ fragment: String, add: Bool = false) throws -> MTLRenderPipelineState {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: vertex)
            desc.fragmentFunction = library.makeFunction(name: fragment)
            let color = desc.colorAttachments[0]!
            color.pixelFormat = fragment == "finish" ? .bgra8Unorm_srgb : .rgba16Float
            if add {
                color.isBlendingEnabled = true
                color.sourceRGBBlendFactor = .one
                color.destinationRGBBlendFactor = .one
            }
            return try device.makeRenderPipelineState(descriptor: desc)
        }
        opaque = try pipeline("sprite", "paint")
        additive = try pipeline("sprite", "paint", add: true)
        extract = try pipeline("screen", "extract")
        finish = try pipeline("screen", "finish")
        blur = MPSImageGaussianBlur(device: device, sigma: 6)
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        studio.drain()
        guard let drawable = view.currentDrawable else { return }
        _ = render(to: drawable.texture, time: clockTime(), look: studio.prefs.look, drawable: drawable)
    }

    private func collect(_ now: Double, _ look: Look) {
        let state = studio.performance
        state.advance(now, history: look.history)
        for i in active.indices { active[i] = 0 }
        keyboard.removeAll(keepingCapacity: true)
        bars.removeAll(keepingCapacity: true)
        lights.removeAll(keepingCapacity: true)
        sparks.removeAll(keepingCapacity: true)
        var tails = [Int: Sprite]()
        for n in state.notes where (21...108).contains(n.key) {
            let k = Key.all[n.key - 21]
            let age = Float(max(0, now - n.start))
            let off = Float(max(0, now - n.up))
            let release = Float(max(0, now - n.damp))
            let strength = 0.32 + 0.68 * n.velocity
            if !n.up.isFinite { active[n.key - 21] = strength }
            let intensity = strength * (n.up.isFinite ? 0.39 : 0.84) * exp(-release * 9)
            let s = Sprite(k, n.velocity, V(age, off, intensity, Float(n.id % 3000)))
            if off < Float(look.history) { bars.append(s) }
            if age < 1.9 && look.sparks > 0 { sparks.append(s) }
            if intensity > 0.004 || age < 0.5 { tails[n.key] = s }
        }
        lights.append(contentsOf: tails.values)
        for k in Key.layered { keyboard.append(Sprite(k, active[k.note - 21])) }
    }

    @discardableResult func render(
        to target: MTLTexture, time: Double, look: Look, drawable: CAMetalDrawable? = nil
    )
        -> MTLCommandBuffer?
    {
        collect(time, look)
        let t = time - origin
        let colors = look.colors(time: t, energy: studio.performance.energy)
        let layout = StageLayout(CGSize(width: target.width, height: target.height))
        let span = Float(layout.height - layout.baseline)
        var uniforms = (
            V(colors.0 * colors.0, 1), V(colors.1 * colors.1, 1),
            V(Float(t), span / Float(look.history), Float(look.sparks), Float(look.bloom)),
            V(Float(layout.height), Float(layout.baseline), span, Float(look.guides.rawValue))
        )
        let scale = min(1.0, 2880 / Double(max(target.width, target.height)))
        let w = Int((Double(target.width) * scale).rounded())
        let h = Int((Double(target.height) * scale).rounded())
        guard min(w, h) >= 16, let cmd = queue.makeCommandBuffer() else { return nil }
        if scene?.width != w || scene?.height != h {
            func texture(_ divisor: Int) -> MTLTexture? {
                let d = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba16Float, width: w / divisor, height: h / divisor, mipmapped: false)
                d.usage = [.renderTarget, .shaderRead, .shaderWrite]
                d.storageMode = .private
                return device.makeTexture(descriptor: d)
            }
            scene = texture(1)
            small = texture(4)
            glow = texture(4)
        }
        guard let scene, let small, let glow else { return nil }
        func pass(_ texture: MTLTexture) -> MTLRenderCommandEncoder? {
            let d = MTLRenderPassDescriptor()
            d.colorAttachments[0].texture = texture
            d.colorAttachments[0].loadAction = .clear
            d.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
            d.colorAttachments[0].storeAction = .store
            return cmd.makeRenderCommandEncoder(descriptor: d)
        }
        guard let enc = pass(scene) else { return nil }
        enc.setVertexBytes(&uniforms, length: 64, index: 0)
        enc.setFragmentBytes(&uniforms, length: 64, index: 0)
        func paint(_ code: Int32, _ items: [Sprite], count: Int? = nil) {
            guard !items.isEmpty else { return }
            var kind = code
            enc.setRenderPipelineState(code == 0 || code == 2 ? opaque : additive)
            enc.setVertexBytes(&kind, length: 4, index: 2)
            enc.setFragmentBytes(&kind, length: 4, index: 2)
            let length = items.count * MemoryLayout<Sprite>.stride
            if length <= 4096 {
                enc.setVertexBytes(items, length: length, index: 1)
            } else {
                guard let buffer = device.makeBuffer(bytes: items, length: length) else { return }
                enc.setVertexBuffer(buffer, offset: 0, index: 1)
            }
            enc.drawPrimitives(
                type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: count ?? items.count)
        }
        paint(0, keyboard, count: 1)
        paint(1, keyboard, count: 430)
        paint(3, bars)
        paint(2, keyboard)
        paint(4, lights)
        let recent = sparks.count > 128 ? Array(sparks.suffix(128)) : sparks
        paint(5, recent, count: recent.count * 160)
        enc.endEncoding()

        guard let down = pass(small) else { return nil }
        down.setRenderPipelineState(extract)
        down.setFragmentTexture(scene, index: 0)
        down.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        down.endEncoding()
        blur.encode(commandBuffer: cmd, sourceTexture: small, destinationTexture: glow)
        guard let out = pass(target) else { return nil }
        out.setRenderPipelineState(finish)
        out.setFragmentTexture(scene, index: 0)
        out.setFragmentTexture(glow, index: 1)
        out.setFragmentBytes(&uniforms, length: 64, index: 0)
        out.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        out.endEncoding()
        if let drawable { cmd.present(drawable) }
        cmd.commit()
        return cmd
    }
}
