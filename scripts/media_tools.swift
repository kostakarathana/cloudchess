// Approval/review media helpers (AVFoundation; ffmpeg is not installed).
//   swift scripts/media_tools.swift compress <in.mp4> <out.mp4> [start-seconds] [end-seconds]
//   swift scripts/media_tools.swift sheet <in.mp4> <out.png> [frames=12]
// compress: re-encodes with the 960x540-class preset (CC_PRESET overrides) (portrait keeps its aspect), optional trim.
// sheet: a contact sheet of evenly spaced frames for a quick visual check.
import AVFoundation
import AppKit

let args = CommandLine.arguments
func fail(_ message: String) -> Never { FileHandle.standardError.write((message + "\n").data(using: .utf8)!); exit(1) }
guard args.count >= 4 else { fail("usage: compress|sheet <in> <out> ...") }
let input = URL(fileURLWithPath: args[2]), output = URL(fileURLWithPath: args[3])
let asset = AVURLAsset(url: input)
let semaphore = DispatchSemaphore(value: 0)

switch args[1] {
case "compress":
    try? FileManager.default.removeItem(at: output)
    let preset = ProcessInfo.processInfo.environment["CC_PRESET"] ?? AVAssetExportPreset960x540  // e.g. AVAssetExportPreset640x480
    guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { fail("no export session") }
    session.outputURL = output; session.outputFileType = .mp4; session.shouldOptimizeForNetworkUse = true
    if args.count >= 6, let start = Double(args[4]), let end = Double(args[5]) {
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: CMTime(seconds: end, preferredTimescale: 600))
    }
    session.exportAsynchronously { semaphore.signal() }
    semaphore.wait()
    guard session.status == .completed else { fail("export failed: \(String(describing: session.error))") }
    let size = (try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0
    print("wrote \(output.lastPathComponent) \(size / 1024) KB, \(String(format: "%.1f", asset.duration.seconds)) s source")
case "sheet":
    let count = args.count >= 5 ? Int(args[4]) ?? 12 : 12
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: 300, height: 650)
    generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
    let duration = asset.duration.seconds
    var images: [(Double, CGImage)] = []
    for i in 0..<count {
        let t = duration * (Double(i) + 0.5) / Double(count)
        if let image = try? generator.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: nil) { images.append((t, image)) }
    }
    guard let first = images.first?.1 else { fail("no frames") }
    let w = first.width, h = first.height, columns = 6, rows = (images.count + columns - 1) / columns
    let canvas = NSImage(size: NSSize(width: w * columns, height: (h + 24) * rows))
    canvas.lockFocus()
    NSColor.white.setFill(); NSRect(origin: .zero, size: canvas.size).fill()
    for (n, (t, image)) in images.enumerated() {
        let x = (n % columns) * w, y = Int(canvas.size.height) - (n / columns + 1) * (h + 24)
        NSImage(cgImage: image, size: NSSize(width: w, height: h)).draw(in: NSRect(x: x, y: y + 24, width: w, height: h))
        NSString(string: String(format: "%.1fs", t)).draw(at: NSPoint(x: x + 6, y: y + 4), withAttributes: [.font: NSFont.systemFont(ofSize: 16)])
    }
    canvas.unlockFocus()
    guard let tiff = canvas.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { fail("encode failed") }
    try! png.write(to: output)
    print("wrote \(output.lastPathComponent): \(images.count) frames over \(String(format: "%.1f", duration)) s")
default: fail("unknown command")
}
