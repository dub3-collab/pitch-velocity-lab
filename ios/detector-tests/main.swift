import Foundation
// usage: harness file.nv12 width height fps rx ry px py
let a = CommandLine.arguments
let W = Int(a[2])!, H = Int(a[3])!, fps = Double(a[4])!
let cal = Calibration(rubber: Pt(x: Double(a[5])!, y: Double(a[6])!), plate: Pt(x: Double(a[7])!, y: Double(a[8])!), width: W, height: H)
let det = PitchDetector(fps: fps)
det.debug = ProcessInfo.processInfo.environment["DEBUG"] != nil
det.setCalibration(cal)
var found: [PitchTrack] = []
det.onPitch = { found.append($0) }
let fh = FileHandle(forReadingAtPath: a[1])!
let fsize = W * H * 3 / 2
var i = 0
let start = Date()
while true {
    let d = fh.readData(ofLength: fsize)
    if d.count < fsize { break }
    d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let p = raw.bindMemory(to: UInt8.self).baseAddress!
        det.process(FrameView(y: p, yStride: W, uv: p + W * H, uvStride: W, width: W, height: H), time: 100.0 + Double(i) / fps)
    }
    i += 1
}
det.flush()
print(String(format: "frames %d  %.2f ms/frame", i, Date().timeIntervalSince(start) * 1000 / Double(i)))
for t in found {
    let m = PitchMetrics.compute(track: t, calib: cal, settings: PitchSettings())!
    print(String(format: "velo %.1f ext %@ relH %@ flight %d hand %d first %d relTfr %.2f catch %d glove %@ scatter %.2f in",
        m.velo, m.extensionFt.map { String(format: "%.2f", $0) } ?? "-", m.releaseHeightFt.map { String(format: "%.2f", $0) } ?? "-",
        t.flight.count, t.hand.count, t.flight[0].f, t.relT * fps, t.catchInfo?.f ?? -1, String(t.catchInfo?.glove ?? false), m.scatterIn ?? -1))
}
