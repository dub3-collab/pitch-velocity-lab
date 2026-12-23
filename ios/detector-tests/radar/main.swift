import Foundation
// usage: harness file.nv12 width height fps focal   -> prints each pitch the live radar reports
let a = CommandLine.arguments
let W = Int(a[2])!, H = Int(a[3])!, fps = Double(a[4])!, F = Double(a[5])!
let det = RadarDetector(width: W, height: H, fps: fps, focal: F)
det.debug = ProcessInfo.processInfo.environment["DEBUG"] != nil
det.onPitch = { m in
    print(String(format: "PITCH %.1f mph span %.1f ft pts %d frames %d-%d catch %@ ext %@", m.velo, m.span, m.points, m.firstFrame, m.lastFrame,
                 m.catchSeen ? "seen" : "not seen", m.ext.map { String(format: "%.2f", $0) } ?? "-"))
}
let fh = FileHandle(forReadingAtPath: a[1])!
let fsize = W * H * 3 / 2
var i = 0
let start = Date()
var fi = 0
let drop = Int(ProcessInfo.processInfo.environment["DROP"] ?? "") ?? 0
func feed(_ d: Data) {
    defer { fi += 1 }
    if drop > 0 && fi % drop == drop - 1 { return }   // a frame the phone dropped
    d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let p = raw.bindMemory(to: UInt8.self).baseAddress!
        det.process(FrameView(y: p, yStride: W, uv: p + W * H, uvStride: W, width: W, height: H), time: Double(fi) / fps)
    }
}
while true {
    let d = fh.readData(ofLength: fsize)
    if d.count < fsize { break }
    feed(d); i += 1
}
// a short blank tail so the last pitch is read out
let blank = Data(repeating: 128, count: fsize)
for _ in 0..<Int(0.5 * fps) { feed(blank) }
print("convert, align, detect, check, label ms/frame:", det.tm.map { String(format: "%.2f", $0 * 1000 / Double(i)) })
print(String(format: "frames %d  %.2f ms/frame  pitches %d", i, Date().timeIntervalSince(start) * 1000 / Double(i), det.count))
