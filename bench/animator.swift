// Test content generator: draws an animated window on the first secondary
// display so active-streaming CPU and latency can be benchmarked repeatably.
import AppKit
import Foundation

let app = NSApplication.shared
app.setActivationPolicy(.accessory)

final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class AnimView: NSView {
    var t: Double = 0
    override var isOpaque: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let w = bounds.width, h = bounds.height
        let hue = CGFloat((t * 0.11).truncatingRemainder(dividingBy: 1))
        ctx.setFillColor(NSColor(calibratedHue: hue, saturation: 0.55, brightness: 0.32, alpha: 1).cgColor)
        ctx.fill(bounds)
        for i in 0..<26 {
            let x = CGFloat((Double(i) * 53.0 + t * 480.0).truncatingRemainder(dividingBy: Double(w + 140))) - 70
            let y = CGFloat(h * 0.5 + sin(t * 1.7 + Double(i) * 0.7) * (Double(h) * 0.32) - 45)
            let r = CGFloat(38 + 18 * sin(t * 2.3 + Double(i)))
            let c = NSColor(calibratedHue: CGFloat((Double(i) * 0.037 + t * 0.07).truncatingRemainder(dividingBy: 1)),
                            saturation: 0.85, brightness: 0.92, alpha: 0.95)
            ctx.setFillColor(c.cgColor)
            ctx.fillEllipse(in: CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2))
        }
        let text = String(format: "SecondScreen active-content benchmark  t=%.2fs", t)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 26, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        (text as NSString).draw(at: NSPoint(x: 28, y: h - 58), withAttributes: attrs)
    }
}

guard let screen = NSScreen.screens.first(where: { $0.frame.origin.x > 1 }) ?? NSScreen.main else {
    fputs("no screen for animator\n", stderr); exit(1)
}
let rect = NSRect(x: screen.frame.minX + 70, y: screen.frame.minY + 60, width: 760, height: 500)
let window = KeyWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
window.isOpaque = true
window.backgroundColor = .black
window.level = .normal
window.ignoresMouseEvents = true
window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
window.acceptsMouseMovedEvents = false
let view = AnimView(frame: NSRect(origin: .zero, size: rect.size))
window.contentView = view
window.setFrame(rect, display: true)
app.activate(ignoringOtherApps: true)
window.makeKeyAndOrderFront(nil)
window.orderFrontRegardless()
print("animator window \(rect) on screen \(screen.frame), window screen \(window.screen?.frame ?? .zero)")
fflush(stdout)
let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { _ in
    view.t += 1.0 / 60.0
    view.needsDisplay = true
}
RunLoop.main.add(timer, forMode: .common)
app.run()
print("animator done")
