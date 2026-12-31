import MetalKit
import SwiftUI

final class PlayView: MTKView {
    weak var studio: Studio?
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) { mouseDragged(with: event) }
    override func mouseDragged(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let key = StageLayout(bounds.size).keyPoint(p, in: bounds, flipped: isFlipped) else {
            studio?.audition(nil)
            return
        }
        studio?.audition(Key.hit(key.x, key.y), velocity: UInt8(40 + 75 * key.y))
    }
    override func mouseUp(with event: NSEvent) { studio?.audition(nil) }
}

final class App: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let studio = Studio()
    var panel: NSWindow!
    var stageWindow: NSWindow?
    var renderer: Stage?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        func submenu(_ name: String) -> NSMenu {
            let item = menu.addItem(withTitle: name, action: nil, keyEquivalent: "")
            let child = NSMenu(title: name)
            item.submenu = child
            return child
        }
        let app = submenu("PianoFX")
        app.addItem(withTitle: "PianoFX を隠す", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "PianoFX を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let performance = submenu("演奏")
        performance.addItem(withTitle: "全音停止", action: #selector(panic), keyEquivalent: ".").target = self
        performance.addItem(withTitle: "映像の表示切替", action: #selector(toggle), keyEquivalent: "V").target = self
        performance.addItem(withTitle: "コントロールを表示", action: #selector(showControls), keyEquivalent: "1").target =
            self
        let window = submenu("ウインドウ")
        window.addItem(withTitle: "閉じる", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "フルスクリーン", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
            .keyEquivalentModifierMask = [.control, .command]
        NSApp.mainMenu = menu
        NSApp.windowsMenu = window
        let host = NSHostingController(rootView: Controls(studio: studio) { [weak self] in self?.toggle() })
        host.sizingOptions = [.preferredContentSize, .minSize, .maxSize]
        panel = NSWindow(contentViewController: host)
        panel.styleMask = [.titled, .closable, .miniaturizable]
        panel.title = "PianoFX"
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.center()
        panel.setFrameAutosaveName("PianoFX Controls")
        studio.start()
        showControls()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func panic() { studio.panic() }
    @objc func showControls() { panel.makeKeyAndOrderFront(nil) }

    @objc func toggle() {
        if let stageWindow {
            stageWindow.close()
            return
        }
        studio.stageError = ""
        guard let device = MTLCreateSystemDefaultDevice(),
            let url = Bundle.main.url(forResource: "Stage", withExtension: "metal")
        else {
            studio.stageError = "Metal または描画シェーダーが利用できません"
            return
        }
        do {
            let stage = try Stage(studio, device: device, shader: url)
            let w = min(1088, (panel.screen?.visibleFrame.width ?? 1300) * 0.8)
            let view = PlayView(frame: NSRect(x: 0, y: 0, width: w, height: w * 9 / 16), device: device)
            view.studio = studio
            view.colorPixelFormat = .bgra8Unorm_srgb
            view.preferredFramesPerSecond = 60
            view.delegate = stage
            let window = NSWindow(
                contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered, defer: false)
            window.title = "PianoFX  •  Live"
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = .black
            window.isReleasedWhenClosed = false
            window.collectionBehavior = .fullScreenPrimary
            window.contentView = view
            window.contentMinSize = NSSize(width: 480, height: 270)
            window.delegate = self
            window.center()
            window.setFrameAutosaveName("PianoFX Live")
            renderer = stage
            stageWindow = window
            studio.performance.showing = true
            studio.stageOpen = true
            window.makeKeyAndOrderFront(nil)
        } catch { studio.stageError = error.localizedDescription }
    }

    func windowWillClose(_ notification: Notification) {
        guard let win = notification.object as? NSWindow else { return }
        if win === stageWindow {
            studio.audition(nil)
            (win.contentView as? MTKView)?.isPaused = true
            renderer = nil
            stageWindow = nil
            studio.performance.showing = false
            studio.stageOpen = false
            if !panel.isVisible { showControls() }
        } else if win === panel {
            studio.audition(nil)
            if stageWindow == nil { NSApp.terminate(nil) }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showControls()
        return true
    }
    func applicationDidResignActive(_ notification: Notification) { studio.audition(nil) }
    func applicationWillTerminate(_ notification: Notification) { studio.stop() }
}

let delegate = App()
let application = NSApplication.shared
application.setActivationPolicy(.regular)
application.delegate = delegate
application.run()
