import Foundation
// usage: marks file.nv12 width height
let a = CommandLine.arguments
let W = Int(a[2])!, H = Int(a[3])!
let fh = FileHandle(forReadingAtPath: a[1])!
let fsize = W * H * 3 / 2
let mf = MarkFinder(width: W, height: H)
var i = 0
while true {
    let d = fh.readData(ofLength: fsize)
    if d.count < fsize { break }
    if i % 28 == 5 {
        d.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let p = raw.bindMemory(to: UInt8.self).baseAddress!
            mf.add(FrameView(y: p, yStride: W, uv: p + W * H, uvStride: W, width: W, height: H))
        }
    }
    i += 1
}
let t = Date()
if let r = mf.find() { print("frames", mf.count, "rubber", r.rubber, "plate", r.plate, String(format: "%.0f ms", Date().timeIntervalSince(t) * 1000)) } else { print("not found") }
