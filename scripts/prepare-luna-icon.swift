import AppKit
import Foundation

let assetDirectory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let sourceURL = URL(fileURLWithPath: CommandLine.arguments[2])
let outputURLs = [
    assetDirectory.appendingPathComponent("Default.jpeg"),
    assetDirectory.appendingPathComponent("Dark mode.jpeg"),
    assetDirectory.appendingPathComponent("tinted.jpeg"),
    URL(fileURLWithPath: CommandLine.arguments[3])
]

guard let source = NSImage(contentsOf: sourceURL) else {
    fatalError("Could not load Luna icon artwork at \(sourceURL.path)")
}

let canvasSize = NSSize(width: 1024, height: 1024)
let canvas = NSImage(size: canvasSize)
canvas.lockFocus()

// Fill the whole square with the artwork's deep navy background first.
// Then clip the supplied rounded-square artwork to its own navy panel so
// the white wedges outside that panel can never appear in the final icon.
NSColor(calibratedRed: 8.0/255.0, green: 11.0/255.0, blue: 38.0/255.0, alpha: 1).setFill()
NSBezierPath(rect: NSRect(origin: .zero, size: canvasSize)).fill()

let roundedPanel = NSBezierPath(
    roundedRect: NSRect(x: 0, y: 0, width: 1024, height: 1024),
    xRadius: 222,
    yRadius: 222
)
roundedPanel.addClip()
source.draw(
    in: NSRect(origin: .zero, size: canvasSize),
    from: NSRect(origin: .zero, size: source.size),
    operation: .sourceOver,
    fraction: 1.0
)
canvas.unlockFocus()

guard let tiff = canvas.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.96]) else {
    fatalError("Could not encode processed Luna icon")
}

for url in outputURLs {
    try jpeg.write(to: url, options: .atomic)
    print("Wrote \(url.path)")
}
