// Moves the cursor in a loop inside the non-main (virtual) display to generate
// real 60 Hz-class screen changes for active-streaming benchmarks.
// Usage: swift bench/cursor-activity.swift [seconds]
import CoreGraphics
import Foundation

let duration = Double(CommandLine.arguments.dropFirst().first ?? "4") ?? 4

var count: UInt32 = 0
CGGetActiveDisplayList(0, nil, &count)
var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
CGGetActiveDisplayList(count, &ids, &count)
let mainID = CGMainDisplayID()
guard let secondary = ids.prefix(Int(count)).first(where: { $0 != mainID && CGDisplayIsOnline($0) != 0 }) else {
    fputs("cursor-activity: no secondary display found\n", stderr)
    exit(1)
}
let bounds = CGDisplayBounds(secondary)
guard bounds.width > 0, bounds.height > 0 else {
    fputs("cursor-activity: secondary display has zero bounds\n", stderr)
    exit(1)
}
let before = CGEvent(source: nil)?.location ?? .zero
let centerX = bounds.origin.x + bounds.width / 2
let centerY = bounds.origin.y + bounds.height / 2
let radiusX = bounds.width * 0.30
let radiusY = bounds.height * 0.28

let start = Date()
var t = 0.0
while Date().timeIntervalSince(start) < duration {
    let x = centerX + radiusX * sin(t * 7.0)
    let y = centerY + radiusY * cos(t * 5.3)
    CGWarpMouseCursorPosition(CGPoint(x: x, y: y))
    t += 1.0 / 60.0
    usleep(16_000)
}
CGWarpMouseCursorPosition(before)
print("cursor-activity: moved cursor on display \(secondary) for \(String(format: "%.1f", duration))s")
