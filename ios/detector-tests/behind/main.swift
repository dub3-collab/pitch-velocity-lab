import Foundation
// usage: behind file.nv12 width height fps rubL.x rubL.y rubR.x rubR.y plL.x plL.y plR.x plR.y
let a = CommandLine.arguments
let W = Int(a[2])!, H = Int(a[3])!, fps = Double(a[4])!
let v = (5...12).map { Double(a[$0])! }
let cal = BehindCalibration(rubber: [Pt(x: v[0], y: v[1]), Pt(x: v[2], y: v[3])], plate: [Pt(x: v[4], y: v[5]), Pt(x: v[6], y: v[7])], width: W, height: H)
let det = BehindDetector(fps: fps)
det.setCalibration(cal)
var found: [BehindResult] = []
det.onPitch = { found.append($0) }
var cands: [Int: [BehindBlob]] = [:]
if !(ProcessInfo.processInfo.environment["DUMP"] ?? "").isEmpty { det.onCandidates = { cands[$0] = $1 } }
let fh = FileHandle(forReadingAtPath: a[1])!
let fsize = W * H * 3 / 2
var i = 0
let start = Date()
let drop = Int(ProcessInfo.processInfo.environment["DROP"] ?? "") ?? 0
while true {
    let d = fh.readData(ofLength: fsize)
    if d.count < fsize { break }
    if drop > 0 && i % drop == 5 { i += 1; continue }   // simulate a dropped camera frame
    d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
        let p = raw.bindMemory(to: UInt8.self).baseAddress!
        det.process(FrameView(y: p, yStride: W, uv: p + W * H, uvStride: W, width: W, height: H), time: 100.0 + Double(i) / fps)
    }
    i += 1
}
det.flush()
print(String(format: "frames %d  %.2f ms/frame  pitches %d", i, Date().timeIntervalSince(start) * 1000 / Double(i), found.count))
for r in found {
    let m = r.metrics
    print(String(format: "velo %.2f run %.2f ride %.2f side %.2f relH %.2f plateX %.1f in plateY %.2f vaa %.2f pts %d first %d span %.1f",
        m.velo, m.run, m.ride, m.releaseSide, m.releaseHeight, m.plateSide * 12, m.plateHeight, m.vaa, m.points, r.points[0].f, m.spanFt))
}

if let path = ProcessInfo.processInfo.environment["DUMP"], !path.isEmpty {
    var lines: [String] = []
    for (f, cs) in cands.sorted(by: { $0.key < $1.key }) { for c in cs { lines.append(String(format: "%d %.1f %.1f %.2f %.0f %.0f %.0f", f, c.x, c.y, c.dia, c.fl, c.bgL, c.pkM)) } }
    try! lines.joined(separator: "\n").write(toFile: path, atomically: true, encoding: .utf8)
}
