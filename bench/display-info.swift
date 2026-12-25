import CoreGraphics
import Foundation
var count: UInt32 = 0
CGGetActiveDisplayList(0, nil, &count)
var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
CGGetActiveDisplayList(count, &ids, &count)
for id in ids {
    let b = CGDisplayBounds(id)
    let mode = CGDisplayCopyDisplayMode(id)
    print("id=\(id) main=\(id == CGMainDisplayID()) mirrorOf=\(CGDisplayMirrorsDisplay(id)) bounds=\(Int(b.origin.x)),\(Int(b.origin.y)) \(Int(b.width))x\(Int(b.height)) mode=\(mode?.width ?? 0)x\(mode?.height ?? 0)/\(mode?.pixelWidth ?? 0)x\(mode?.pixelHeight ?? 0) online=\(CGDisplayIsOnline(id)) active=\(CGDisplayIsActive(id))")
}
