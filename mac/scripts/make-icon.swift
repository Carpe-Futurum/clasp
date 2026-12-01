// Draws the app icon from the page's favicon (a journal with a bookmark and a speech bubble) and
// writes Resources/AppIcon.icns. Usage: swift scripts/make-icon.swift
import AppKit

// The favicon's 32-unit drawing, placed on the standard macOS icon tile (824 of 1024).
let svg = """
<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 1024 1024'>
<defs><linearGradient id='g' x1='0' y1='0' x2='0' y2='1'><stop offset='0' stop-color='#a5703f'/><stop offset='1' stop-color='#7a4d26'/></linearGradient></defs>
<rect x='100' y='100' width='824' height='824' rx='185' fill='url(#g)'/>
<g transform='translate(100 100) scale(25.75)'>
<path d='M18 26.5v4l1.6-1.3 1.6 1.3v-4z' fill='#d9734e'/>
<rect x='7' y='4.5' width='16' height='22' rx='2.2' fill='#fff8ee'/>
<path d='M10.5 4.5v22' stroke='#d9c3a5' stroke-width='1.6'/>
<rect x='13' y='8.5' width='7' height='3' rx='1' fill='#e6cfb0'/>
<rect x='18.5' y='14' width='8.5' height='5' rx='2.5' fill='#e6cfb0'/>
<circle cx='24.4' cy='16.5' r='1.2' fill='#8a5a2e'/>
</g></svg>
"""
guard let image = NSImage(data: Data(svg.utf8)) else { fatalError("this macOS cannot read SVG") }
let dir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources")
let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(getpid()).iconset")
try? FileManager.default.removeItem(at: set)
try! FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for (pt, scale) in [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)] {
    let px = pt * scale
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: px, height: px))
    NSGraphicsContext.restoreGraphicsState()
    let name = scale == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
    try! rep.representation(using: .png, properties: [:])!.write(to: set.appendingPathComponent(name))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", dir.appendingPathComponent("AppIcon.icns").path]
try! p.run()
p.waitUntilExit()
try? FileManager.default.removeItem(at: set)
print("Wrote \(dir.appendingPathComponent("AppIcon.icns").path)")
