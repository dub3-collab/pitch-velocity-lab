// PitchCore.swift
// Pitch detection and physics. Pure Swift (Foundation only), so it can be tested off the phone.
//
// How it works, frame by frame:
//  1. Each camera frame is cropped to the pitching lane (rubber to just past the plate, ground to ~10 ft up)
//     and downscaled 2x into a gray image plus a "whiteness" image (bright pixels with little colour).
//  2. A three-frame difference isolates what moved in the middle frame. Moving blobs the size of a ball
//     become candidates; large moving blobs (glove, body) are kept to confirm the catch.
//  3. Candidates are linked into tracks that head toward the plate at 45 to 115 mph.
//  4. Once a track is long enough, the ball is followed backwards into the pitcher's hand using whiteness,
//     which pins down the release point. When the track ends at the glove the pitch is reported.

import Foundation

let FT_PER_MPH = 1.4666667
let PITCH_DISTANCE = 60.5                // front of rubber to back point of home plate, ft
let PLATE_FRONT = 60.5 - 17.0 / 12.0     // front edge of the plate, ft
let BALL_FT = 0.242                      // ball diameter, ft

struct Pt: Codable, Equatable {
    var x: Double
    var y: Double
}

/// Two points on the ground in camera-buffer pixels and the distance between them.
/// Bullpen: front of the rubber and back point of the plate, 60 ft 6 in. Catch play or net: the thrower's
/// front foot and the target, at a distance the user sets. Everything is scaled from this.
struct Calibration: Codable, Equatable {
    var rubber: Pt
    var plate: Pt
    var width: Int
    var height: Int
    var distance: Double = PITCH_DISTANCE
    var bullpen: Bool = true

    init(rubber: Pt, plate: Pt, width: Int, height: Int, distance: Double = PITCH_DISTANCE, bullpen: Bool = true) {
        self.rubber = rubber; self.plate = plate; self.width = width; self.height = height
        self.distance = distance; self.bullpen = bullpen
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rubber = try c.decode(Pt.self, forKey: .rubber)
        plate = try c.decode(Pt.self, forKey: .plate)
        width = try c.decode(Int.self, forKey: .width)
        height = try c.decode(Int.self, forKey: .height)
        distance = try c.decodeIfPresent(Double.self, forKey: .distance) ?? PITCH_DISTANCE
        bullpen = try c.decodeIfPresent(Bool.self, forKey: .bullpen) ?? true
    }

    /// Where the ball is caught: front of the plate in a bullpen, else the target.
    var target: Double { bullpen ? PLATE_FRONT : distance }
    var length: Double { hypot(plate.x - rubber.x, plate.y - rubber.y) }
    var ppf: Double { length / distance }
    var u: Pt { Pt(x: (plate.x - rubber.x) / length, y: (plate.y - rubber.y) / length) }
    var n: Pt {
        let a = u
        var v = Pt(x: -a.y, y: a.x)
        if v.y > 0 { v = Pt(x: -v.x, y: -v.y) }   // "up" on screen
        return v
    }
    var isValid: Bool { length > 20 }

    /// Distance from the rubber toward the plate (s) and height above the rubber (h), in feet.
    func toField(_ p: Pt) -> (s: Double, h: Double) {
        let rx = p.x - rubber.x, ry = p.y - rubber.y
        let a = u, b = n, k = ppf
        return ((rx * a.x + ry * a.y) / k, (rx * b.x + ry * b.y) / k)
    }

    func toPx(s: Double, h: Double) -> Pt {
        let a = u, b = n, k = ppf
        return Pt(x: rubber.x + a.x * s * k + b.x * h * k, y: rubber.y + a.y * s * k + b.y * h * k)
    }
}

/// A view onto one bi-planar 4:2:0 camera frame (NV12: Y plane, then interleaved Cb/Cr at half resolution).
struct FrameView {
    let y: UnsafePointer<UInt8>
    let yStride: Int
    let uv: UnsafePointer<UInt8>
    let uvStride: Int
    let width: Int
    let height: Int
}

struct Detection {
    var f: Int
    var x: Double
    var y: Double
    var s: Double
    var h: Double
    var area: Int
    var white: Double
}

struct CatchInfo {
    var f: Int
    var point: Pt
    var glove: Bool
}

/// Everything found for one pitch.
struct PitchTrack {
    var flight: [Detection]
    var hand: [Detection]
    var relT: Double          // release time relative to the first flight point, seconds (<= 0)
    var catchInfo: CatchInfo?
    var fps: Double
}

// MARK: - Physics

struct Physics {
    /// Ball speed decays with distance: v(x) = v0 * exp(-k x). Then x(t) = ln(1 + k v0 t) / k.
    static func k(dragPct: Double) -> Double {
        let p = min(max(dragPct, 0), 30) / 100
        return p > 0 ? -log(1 - p) / 55 : 1e-9
    }

    static func flightX(_ v: Double, _ t: Double, _ k: Double) -> Double {
        log(max(1e-9, 1 + k * v * t)) / k
    }

    struct Fit { var v: Double; var off: Double; var sse: Double; var rms: Double? }

    /// Least-squares fit of s(t) = off + flightX(v, t). Returns speed at t = 0 (ft/s).
    static func fit(_ pts: [(t: Double, s: Double)], k: Double) -> Fit {
        func sse(_ v: Double) -> (Double, Double) {
            var off = 0.0
            for p in pts { off += p.s - flightX(v, p.t, k) }
            off /= Double(pts.count)
            var e = 0.0
            for p in pts { let r = p.s - flightX(v, p.t, k) - off; e += r * r }
            return (e, off)
        }
        var lo = 20.0, hi = 300.0
        for _ in 0..<80 {
            let m1 = lo + (hi - lo) / 3, m2 = hi - (hi - lo) / 3
            if sse(m1).0 < sse(m2).0 { hi = m2 } else { lo = m1 }
        }
        let v = (lo + hi) / 2
        let (e, off) = sse(v)
        return Fit(v: v, off: off, sse: e, rms: pts.count > 2 ? sqrt(e / Double(pts.count - 2)) : nil)
    }

    /// Least-squares polynomial (quadratic with 4+ points, else linear) evaluated at t.
    static func polyAt(_ pts: [(t: Double, h: Double)], _ t: Double) -> Double {
        let c = polyCoef(pts)
        var out = 0.0
        for (i, ci) in c.enumerated() { out += ci * pow(t, Double(i)) }
        return out
    }

    /// Coefficients c0, c1(, c2) of the least-squares fit.
    static func polyCoef(_ pts: [(t: Double, h: Double)]) -> [Double] {
        let n = pts.count
        if n == 0 { return [0] }
        if n == 1 { return [pts[0].h] }
        let deg = n >= 4 ? 2 : 1, m = deg + 1
        var A = [[Double]](repeating: [Double](repeating: 0, count: m + 1), count: m)
        for p in pts {
            for i in 0..<m {
                for j in 0..<m { A[i][j] += pow(p.t, Double(i + j)) }
                A[i][m] += p.h * pow(p.t, Double(i))
            }
        }
        for i in 0..<m {
            var r = i
            for j in (i + 1)..<m where abs(A[j][i]) > abs(A[r][i]) { r = j }
            A.swapAt(i, r)
            if abs(A[i][i]) < 1e-12 { return [pts.map { $0.h }.reduce(0, +) / Double(n)] }
            for j in 0..<m where j != i {
                let q = A[j][i] / A[i][i]
                for c in i...m { A[j][c] -= q * A[i][c] }
            }
        }
        return (0..<m).map { A[$0][m] / A[$0][$0] }
    }
}

struct PitchSettings: Codable, Equatable {
    var avgExtension = 6.0     // ft, for perceived velocity
    var dragPct = 8.0          // % speed lost over 55 ft
    var correctionMph = 0.0    // added to measured velocity
    var moundInches = 10.0
}

struct PitchMetrics: Codable, Equatable {
    var velo: Double                 // release velocity, mph
    var plateVelo: Double            // mph
    var timeToPlate: Double          // s
    var extensionFt: Double?         // nil when the frame rate is too low to place release
    var releaseHeightFt: Double?
    var perceived: Double?
    var points: Int
    var scatterIn: Double?
    var flightTime: Double?          // release to glove, s
    var catchDistance: Double?       // ft from rubber
    var gloveSeen: Bool
    var throwDistance: Double? = nil // release to glove, ft
    var bullpen: Bool = true
    var ivb: Double? = nil           // induced vertical break, inches
    var vaa: Double? = nil           // vertical approach angle, degrees
    // Behind-the-mound view. Sides are arm side positive.
    var run: Double? = nil           // horizontal break, inches
    var releaseSide: Double? = nil   // ft from the rubber's center
    var plateSide: Double? = nil     // ft from the plate's center
    var plateHeight: Double? = nil   // ft
    /// Radar mode (hand-held, any angle): speed from the ball's size; extension only when the catch was seen.
    var radar: Bool? = nil
    var seenFt: Double? = nil        // ft of flight the camera saw

    static func fromRadar(_ r: RadarMetrics, settings: PitchSettings) -> PitchMetrics {
        let k = Physics.k(dragPct: settings.dragPct)
        let v = r.velo + settings.correctionMph, ext = r.ext ?? settings.avgExtension
        let dA = PITCH_DISTANCE - ext, vf = v * FT_PER_MPH
        let T = (exp(k * dA) - 1) / (k * vf)
        let perceived = r.ext.map { e in v * (exp(k * (PITCH_DISTANCE - settings.avgExtension)) - 1) / (exp(k * (PITCH_DISTANCE - e)) - 1) }
        return PitchMetrics(velo: v, plateVelo: v * exp(-k * dA), timeToPlate: T, extensionFt: r.ext, releaseHeightFt: nil,
                            perceived: perceived, points: r.points, scatterIn: nil, flightTime: nil, catchDistance: nil,
                            gloveSeen: r.catchSeen, throwDistance: nil, bullpen: true, radar: true, seenFt: r.span)
    }

    /// Converts a behind-the-mound measurement; `arm` is +1 for a right-hander and -1 for a left-hander.
    static func fromBehind(_ b: BehindMetrics, arm: Double, settings: PitchSettings) -> PitchMetrics {
        PitchMetrics(velo: b.velo + settings.correctionMph, plateVelo: b.plateVelo + settings.correctionMph, timeToPlate: b.timeToPlate,
                     extensionFt: nil, releaseHeightFt: b.releaseHeight, perceived: nil, points: b.points, scatterIn: b.scatterIn,
                     flightTime: nil, catchDistance: nil, gloveSeen: false, throwDistance: nil, bullpen: true,
                     ivb: b.ride, vaa: b.vaa, run: b.run * arm, releaseSide: b.releaseSide * arm,
                     plateSide: b.plateSide * arm, plateHeight: b.plateHeight)
    }

    static func compute(track: PitchTrack, calib: Calibration, settings: PitchSettings) -> PitchMetrics? {
        let fl = track.flight
        guard fl.count >= 2 else { return nil }
        let k = Physics.k(dragPct: settings.dragPct), C = track.fps
        let f0 = fl[0].f
        let pts = fl.map { (t: Double($0.f - f0) / C, s: $0.s) }
        let F = Physics.fit(pts, k: k)
        let tr = track.relT
        let ext = F.off + Physics.flightX(F.v, tr, k)
        let vRel = F.v / (1 + k * F.v * tr)
        // Radar and Trackman report total speed: add the up/down part of the release velocity.
        let hp = fl.map { (t: Double($0.f - f0) / C, h: $0.h) }
        let hc = Physics.polyCoef(hp)
        let c1 = hc.count > 1 ? hc[1] : 0, c2 = hc.count > 2 ? hc[2] : 0
        let vh = { (t: Double) -> Double in c1 + 2 * c2 * t }
        let vh0 = fl.count >= 4 ? vh(tr) : 0
        let v0 = hypot(vRel, vh0) / FT_PER_MPH + settings.correctionMph
        let v0f = vRel + settings.correctionMph * FT_PER_MPH
        let dA = calib.target - ext
        let T = (exp(k * dA) - 1) / (k * v0f)
        let vPlate = v0 * exp(-k * dA)
        let perceived = v0 * (exp(k * (calib.target - settings.avgExtension)) - 1) / (exp(k * dA) - 1)
        let relH = Physics.polyAt(hp, tr) + (calib.bullpen ? settings.moundInches / 12 : 0)

        var flightTime: Double? = nil, catchDist: Double? = nil, thrown: Double? = nil
        if let c = track.catchInfo {
            let tc = Double(c.f - f0) / C - tr
            flightTime = tc
            catchDist = calib.toField(c.point).s
            if c.glove { thrown = catchDist! - ext }
        }
        let slow = C < 100, pen = calib.bullpen
        // Trackman-style movement: induced vertical break (ride compared with gravity alone) and approach angle.
        let tilt = pen ? atan((10.0 / 12) / 60.5) : 0
        let haveBreak = pen && !slow && fl.count >= 10  // IVB and VAA are pitch stats; skip them for catch play and nets
        let ivb: Double? = haveBreak ? 0.5 * (2 * c2 + 32.174 * cos(tilt)) * T * T * 12 : nil
        let vaa: Double? = haveBreak && pen ? (atan2(vh(tr + T), v0f * exp(-k * dA)) - tilt) * 180 / .pi : nil
        return PitchMetrics(velo: v0, plateVelo: vPlate, timeToPlate: T,
                            extensionFt: slow || !pen ? nil : ext,
                            releaseHeightFt: slow ? nil : relH,
                            perceived: slow || !pen ? nil : perceived,
                            points: fl.count, scatterIn: F.rms.map { $0 * 12 },
                            flightTime: flightTime, catchDistance: catchDist,
                            gloveSeen: track.catchInfo?.glove ?? false,
                            throwDistance: thrown, bullpen: pen, ivb: ivb, vaa: vaa)
    }
}

// MARK: - Detector

final class PitchDetector {
    struct Crop {
        var x0 = 0, y0 = 0, W = 0, H = 0      // x0, y0 in full pixels (even); W, H downscaled size
        var d = 0.0, stepMax = 0.0, aMin = 0.0, aMax = 0.0, ext = 0.0
    }

    private final class Frame {
        var f = -1
        var t = 0.0
        var g: [UInt8]
        var wh: [UInt8]
        init(size: Int) { g = [UInt8](repeating: 0, count: size); wh = [UInt8](repeating: 0, count: size) }
    }

    private final class Chain {
        var pts: [Detection]
        var vs: Double
        var vh: Double
        var done = false
        init(pts: [Detection], vs: Double, vh: Double) { self.pts = pts; self.vs = vs; self.vh = vh }
    }

    let fps: Double
    var dragPct = 8.0
    var debug = false
    private(set) var calib: Calibration?
    private(set) var crop = Crop()

    private var ring: [Frame] = []
    private var ringHead = 0
    private var ringCount = 0
    private let ringSize = 64
    private var t0: Double?
    private var lastF = -1
    private var holdUntil = -Double.infinity

    // scanner state
    private var chains: [Chain] = []
    private var seeds: [Detection] = []
    private var seedTaken = Set<Int>()
    private var best: Chain?
    private var stopAt = Int.max
    private var bigs: [Int: [Detection]] = [:]
    private var earlyBack: (firstF: Int, back: [Detection])?
    private var lastActivityF = 0

    /// Called on the detector's queue when a pitch has been caught.
    var onPitch: ((PitchTrack) -> Void)?

    init(fps: Double) { self.fps = fps }

    func setCalibration(_ c: Calibration?) {
        calib = c
        ring = []
        ringCount = 0
        ringHead = 0
        resetScanner()
        guard let c = c, c.isValid else { return }
        // crop around the lane: s from -4 to 68 ft, h from -1.5 to 10.5 ft
        let far = c.distance + 7.5
        let corners = [(-4.0, -1.5), (-4.0, 10.5), (far, -1.5), (far, 10.5)].map { c.toPx(s: $0.0, h: $0.1) }
        var x0 = Int(floor(corners.map { $0.x }.min()!)), x1 = Int(ceil(corners.map { $0.x }.max()!))
        var y0 = Int(floor(corners.map { $0.y }.min()!)), y1 = Int(ceil(corners.map { $0.y }.max()!))
        x0 = max(0, x0) & ~1; y0 = max(0, y0) & ~1
        x1 = min(c.width - 2, x1); y1 = min(c.height - 2, y1)
        var cr = Crop()
        cr.x0 = x0; cr.y0 = y0
        cr.W = max(8, (x1 - x0) / 2); cr.H = max(8, (y1 - y0) / 2)
        let ppf = c.ppf / 2
        cr.d = BALL_FT * ppf
        cr.stepMax = 115 * FT_PER_MPH / fps * ppf
        cr.aMin = max(2, 0.12 * cr.d * cr.d)
        cr.aMax = (cr.d + 3) * (cr.d + 0.6 * cr.stepMax + 3) * 1.4 + 8
        cr.ext = cr.d + cr.stepMax + 6
        crop = cr
        let size = cr.W * cr.H
        ring = (0..<ringSize).map { _ in Frame(size: size) }
    }

    func resetScanner() {
        chains = []; seeds = []; seedTaken = []; best = nil; stopAt = Int.max; bigs = [:]; earlyBack = nil
    }

    private func fromC(_ x: Double, _ y: Double) -> Pt {
        Pt(x: Double(crop.x0) + x * 2 + 0.5, y: Double(crop.y0) + y * 2 + 0.5)
    }

    private func frame(at back: Int) -> Frame? {   // 0 = newest
        guard back < ringCount else { return nil }
        return ring[(ringHead - 1 - back + ringSize * 2) % ringSize]
    }

    private func frame(f: Int) -> Frame? {
        for i in 0..<ringCount { if let fr = frame(at: i), fr.f == f { return fr } }
        return nil
    }

    /// Feed one camera frame. `time` is its presentation time in seconds.
    func process(_ v: FrameView, time: Double) {
        guard let c = calib, c.isValid, !ring.isEmpty, v.width == c.width, v.height == c.height else { return }
        if t0 == nil { t0 = time }
        let f = Int(((time - t0!) * fps).rounded())
        guard f > lastF else { return }
        lastF = f

        // 1. crop + downscale into the ring
        let slot = ring[ringHead]
        slot.f = f; slot.t = time
        let W = crop.W, H = crop.H, x0 = crop.x0, y0 = crop.y0
        slot.g.withUnsafeMutableBufferPointer { g in
            slot.wh.withUnsafeMutableBufferPointer { wh in
                for Y in 0..<H {
                    let sy = y0 + Y * 2
                    let r0 = v.y + sy * v.yStride + x0, r1 = r0 + v.yStride
                    let uvRow = v.uv + (sy / 2) * v.uvStride + x0
                    let o = Y * W
                    for X in 0..<W {
                        let sx = X * 2
                        let val = (Int(r0[sx]) + Int(r0[sx + 1]) + Int(r1[sx]) + Int(r1[sx + 1]) + 2) >> 2
                        g[o + X] = UInt8(val)
                        let cb = Int(uvRow[sx]) - 128, cr = Int(uvRow[sx + 1]) - 128
                        wh[o + X] = abs(cb) + abs(cr) < 28 ? UInt8(val) : 0
                    }
                }
            }
        }
        ringHead = (ringHead + 1) % ringSize
        ringCount = min(ringCount + 1, ringSize)

        // 2. detect + link
        guard ringCount >= 3, time > holdUntil, let A = frame(at: 2), let M = frame(at: 1), let B = frame(at: 0) else { return }
        let (ball, big) = blobs(A, M, B)
        if debug { print("f", M.f, "cands", ball.prefix(6).map { String(format: "(%.2f,%.2f a%d w%.0f)", $0.s, $0.h, $0.area, $0.white) }.joined(separator: " "), "chains", chains.count, "best", best?.pts.count ?? 0) }
        step(f: M.f, cands: ball, big: big)

        // 3. follow the ball back into the hand while those frames are still in memory
        if fps >= 100, let b = best, b.pts.count >= 20, earlyBack == nil || earlyBack!.firstF != b.pts[0].f {
            let pts = cleanTrack(b.pts)
            if pts.count >= 6 { earlyBack = (b.pts[0].f, collectBack(pts)); if debug { print("collectBack at", M.f, "chainStart", b.pts[0].f, "clean0", pts[0].f, "ring", frame(at: ringCount - 1)?.f ?? -1) } }
        }

        // 4. finished pitch?
        if let b = best, M.f >= stopAt {
            finish(b, now: time)
        } else if best == nil, M.f - lastActivityF > Int(fps * 20) {
            lastActivityF = M.f
            resetScanner()      // keep memory bounded while idle
        }
    }

    /// Report a pitch still in progress (for example when the camera stops right after the catch).
    func flush() {
        if let b = best { finish(b, now: -Double.infinity) }
    }

    private func finish(_ b: Chain, now: Double) {
        var pts = cleanTrack(b.pts)
        guard let first = pts.first else { resetScanner(); return }
        // Points the chain followed before its clean flight part (often the ball still in the hand)
        // plus whatever the backward trace found further back.
        var backByF: [Int: Detection] = [:]
        if earlyBack?.firstF == b.pts[0].f { for d in earlyBack!.back where d.f < first.f { backByF[d.f] = d } }
        for d in b.pts where d.f < first.f { backByF[d.f] = d }
        let back = backByF.values.sorted { $0.f > $1.f }
        let bg = bigs
        resetScanner()
        holdUntil = now + 0.3
        lastActivityF = lastF
        guard pts.count >= 3 else { return }
        var hand: [Detection] = []
        var relT = fps >= 100 ? 0 : -0.5 / fps
        if debug { print("track", pts.prefix(8).map { String(format: "%d:%.3f", $0.f, $0.s) }); print("back", back.map { String(format: "%d:%.3f", $0.f, $0.s) }) }
        if fps >= 100 && !back.isEmpty {
            let r = classify(back: back, pts: pts)
            pts = r.flight; hand = r.hand; relT = r.relT
        } else if fps >= 100 {
            relT = -0.5 / fps
        }
        let ci = findCatch(pts, bigs: bg)
        onPitch?(PitchTrack(flight: pts, hand: hand, relT: relT, catchInfo: ci, fps: fps))
    }

    // MARK: blobs

    private func blobs(_ A: Frame, _ M: Frame, _ B: Frame) -> ([Detection], [Detection]) {
        guard let c = calib else { return ([], []) }
        let W = crop.W, H = crop.H
        let x0 = 1, x1 = W - 2, y0 = 1, y1 = H - 2
        let w = x1 - x0 + 1, h = y1 - y0 + 1
        var m = [UInt8](repeating: 0, count: w * h)
        var sum = 0
        A.g.withUnsafeBufferPointer { a in
            M.g.withUnsafeBufferPointer { mg in
                B.g.withUnsafeBufferPointer { bb in
                    m.withUnsafeMutableBufferPointer { mm in
                        for y in y0...y1 {
                            let r = y * W, o = (y - y0) * w - x0
                            for x in x0...x1 {
                                let i = r + x
                                let bv = Int(mg[i])
                                let v = min(abs(bv - Int(a[i])), abs(Int(bb[i]) - bv))
                                mm[o + x] = UInt8(v)
                                sum += v
                            }
                        }
                    }
                }
            }
        }
        let th = UInt8(min(255, max(16, Double(sum) / Double(m.count) * 5 + 8)))
        var seen = [Bool](repeating: false, count: w * h)
        var q = [Int](); q.reserveCapacity(1024)
        var ball: [Detection] = [], big: [Detection] = []
        for i in 0..<m.count where m[i] >= th && !seen[i] {
            q.removeAll(keepingCapacity: true)
            q.append(i); seen[i] = true
            var sx = 0.0, sy = 0.0, sw = 0.0, cnt = 0, wsum = 0.0
            var bx0 = Int.max, bx1 = -1, by0 = Int.max, by1 = -1
            while let j = q.popLast() {
                let x = j % w, y = j / w, wt = Double(m[j])
                sx += Double(x) * wt; sy += Double(y) * wt; sw += wt; cnt += 1
                wsum += Double(M.wh[(y + y0) * W + x + x0])
                bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
                if x > 0, !seen[j - 1], m[j - 1] >= th { seen[j - 1] = true; q.append(j - 1) }
                if x < w - 1, !seen[j + 1], m[j + 1] >= th { seen[j + 1] = true; q.append(j + 1) }
                if y > 0, !seen[j - w], m[j - w] >= th { seen[j - w] = true; q.append(j - w) }
                if y < h - 1, !seen[j + w], m[j + w] >= th { seen[j + w] = true; q.append(j + w) }
            }
            let p = fromC(Double(x0) + sx / sw, Double(y0) + sy / sw)
            let fp = c.toField(p)
            let det = Detection(f: M.f, x: p.x, y: p.y, s: fp.s, h: fp.h, area: cnt, white: wsum / Double(cnt))
            let a = Double(cnt)
            if a > crop.aMax || Double(bx1 - bx0) > crop.ext || Double(by1 - by0) > crop.ext {
                if a > crop.aMax { big.append(det) }
            } else if a >= crop.aMin {
                ball.append(det)
            }
        }
        ball.sort { $0.white > $1.white }
        if ball.count > 40 { ball.removeLast(ball.count - 40) }
        return (ball, big)
    }

    // MARK: linking

    private var minPts: Int { fps >= 200 ? 8 : fps >= 100 ? 6 : 4 }

    private func good(_ ch: Chain) -> Bool {
        ch.pts.count >= minPts && ch.pts.last!.s - ch.pts[0].s >= min(12, 0.4 * (calib?.distance ?? 60.5))
    }

    private func step(f: Int, cands: [Detection], big: [Detection]) {
        let vmin = ((calib?.bullpen ?? true) ? 45 : 30) * FT_PER_MPH / fps, vmax = 115 * FT_PER_MPH / fps
        bigs[f] = big.filter { $0.s > 40 }
        if bigs.count > 400, let oldest = bigs.keys.min() { bigs.removeValue(forKey: oldest) }
        var used = [Bool](repeating: false, count: cands.count)
        chains.sort { $0.pts.count > $1.pts.count }
        for ch in chains where !ch.done {
            let L = ch.pts.last!, gap = Double(f - L.f)
            // a long track can coast through frames where the ball is hidden (white background, glare)
            let long = ch.pts.count >= 8
            let ps = L.s + ch.vs * gap, ph = L.h + ch.vh * gap, tol = 0.3 + (long ? 0.04 : 0.2) * gap
            var bi = -1, bd = tol
            for (i, c) in cands.enumerated() where !used[i] {
                let d = hypot(c.s - ps, (c.h - ph) * 1.3)
                if d < bd { bd = d; bi = i }
            }
            if bi >= 0 {
                let sp = (cands[bi].s - L.s) / gap
                if sp < vmin * 0.8 || sp > vmax * 1.1 { bi = -1 }    // must still move like a pitch
            }
            if bi >= 0 {
                let bc = cands[bi]; used[bi] = true
                let vs = (bc.s - L.s) / gap, vh = (bc.h - L.h) / gap, sm = ch.pts.count > 3
                ch.vs = sm ? ch.vs * 0.7 + vs * 0.3 : vs
                ch.vh = sm ? ch.vh * 0.7 + vh * 0.3 : vh
                ch.pts.append(bc)
            } else if gap >= (long ? max(3, (0.08 * fps).rounded()) : 3) || (ch.pts.count < 4 && gap >= 2) {
                ch.done = true
            }
        }
        var keptSeeds: [Detection] = []
        for sd in seeds {
            let gap = Double(f - sd.f)
            var taken = false
            for (i, c) in cands.enumerated() where !used[i] {
                let ds = c.s - sd.s, dh = c.h - sd.h
                if ds >= vmin * gap && ds <= vmax * gap && abs(dh) < 0.3 * ds + 0.1 {
                    used[i] = true
                    chains.append(Chain(pts: [sd, c], vs: ds / gap, vh: dh / gap))
                    taken = true
                    break
                }
            }
            if !taken && f - sd.f < 2 { keptSeeds.append(sd) }
        }
        for (i, c) in cands.enumerated() where !used[i] { keptSeeds.append(c) }
        if keptSeeds.count > 120 { keptSeeds.removeFirst(keptSeeds.count - 120) }
        seeds = keptSeeds
        chains = chains.filter { !$0.done || good($0) }
        for ch in chains where good(ch) {
            if best == nil || ch.pts.count > best!.pts.count { best = ch }
        }
        if let b = best, b.done, stopAt == Int.max { stopAt = f + 6 }
        if best != nil { lastActivityF = f }
    }

    /// Drop points that do not fit one free-flight curve, then keep the longest unbroken run.
    func cleanTrack(_ input: [Detection]) -> [Detection] {
        let k = Physics.k(dragPct: dragPct)
        var P = input
        var it = 0
        while it < 4 && P.count > 4 {
            it += 1
            let t0 = P[0].f
            let F = Physics.fit(P.map { (t: Double($0.f - t0) / fps, s: $0.s) }, k: k)
            let hs = P.map { (t: Double($0.f - t0) / fps, h: $0.h) }
            let res = P.map { p -> Double in
                let t = Double(p.f - t0) / fps
                return hypot(p.s - F.off - Physics.flightX(F.v, t, k), p.h - Physics.polyAt(hs, t))
            }
            let med = res.sorted()[res.count / 2], lim = max(0.12, 4 * med)
            let Q = zip(P, res).filter { $0.1 < lim }.map { $0.0 }
            if Q.count == P.count { break }
            P = Q
        }
        var runs: [[Detection]] = [], cur: [Detection] = []
        for p in P {
            if let last = cur.last, Double(p.f - last.f) > max(3, (0.1 * fps).rounded()) { runs.append(cur); cur = [] }
            cur.append(p)
        }
        runs.append(cur)
        return runs.max { $0.count < $1.count } ?? []
    }

    // MARK: into the hand

    /// Walk backwards from the first flight point, looking for the white ball near where it should be.
    private func collectBack(_ pts: [Detection]) -> [Detection] {
        guard let c = calib else { return [] }
        let k = Physics.k(dragPct: dragPct), t0 = pts[0].f
        let F = Physics.fit(pts.map { (t: Double($0.f - t0) / fps, s: $0.s) }, k: k)
        let whites = pts.map { $0.white }.sorted()
        let wRef = whites.isEmpty ? 200 : max(1, whites[whites.count / 2])
        let wTh = UInt8(min(250, max(110, wRef * 0.75)))
        let n3 = min(3, pts.count - 1)
        var vs = F.v / fps
        let vh = (pts[n3].h - pts[0].h) / Double(max(1, pts[n3].f - pts[0].f))
        let ppfC = c.ppf / 2
        var cur = pts[0]
        var back: [Detection] = []
        var miss = 0
        var f = t0 - 1
        while f >= t0 - 14 && miss < 2 {
            defer { f -= 1 }
            guard let fr = frame(f: f) else { continue }
            let gap = Double(cur.f - f)
            let ps = cur.s - vs * gap, ph = cur.h - vh * gap
            let pp = c.toPx(s: ps, h: ph)
            let cx = (pp.x - Double(crop.x0) - 0.5) / 2, cy = (pp.y - Double(crop.y0) - 0.5) / 2
            let R = max(4, (0.45 + 0.15 * gap) * ppfC)
            let x0 = max(0, Int(floor(cx - R))), x1 = min(crop.W - 1, Int(ceil(cx + R)))
            let y0 = max(0, Int(floor(cy - R))), y1 = min(crop.H - 1, Int(ceil(cy + R)))
            if x1 <= x0 || y1 <= y0 { break }
            let w = x1 - x0 + 1, hh = y1 - y0 + 1
            var seen = [Bool](repeating: false, count: w * hh)
            var bestB: (dd: Double, p: Pt)? = nil
            func white(_ x: Int, _ y: Int) -> Bool { fr.wh[(y + y0) * crop.W + x + x0] >= wTh }
            for y in 0..<hh {
                for x in 0..<w {
                    let li = y * w + x
                    if seen[li] || !white(x, y) { continue }
                    var stack = [li]; seen[li] = true
                    var n = 0, sx = 0.0, sy = 0.0
                    while let j = stack.popLast() {
                        let jx = j % w, jy = j / w
                        n += 1; sx += Double(jx); sy += Double(jy)
                        for (nx, ny) in [(jx - 1, jy), (jx + 1, jy), (jx, jy - 1), (jx, jy + 1)] {
                            if nx < 0 || ny < 0 || nx >= w || ny >= hh { continue }
                            let nj = ny * w + nx
                            if seen[nj] || !white(nx, ny) { continue }
                            seen[nj] = true; stack.append(nj)
                        }
                    }
                    if Double(n) > crop.aMax * 1.5 { continue }
                    let bx = Double(x0) + sx / Double(n), by = Double(y0) + sy / Double(n)
                    let dd = hypot(bx - cx, by - cy)
                    if dd < R && (bestB == nil || dd < bestB!.dd) { bestB = (dd, fromC(bx, by)) }
                }
            }
            if let b = bestB {
                let fp = c.toField(b.p)
                let g2 = Double(cur.f - f)
                vs = min(vs, max(vs * 0.6, (cur.s - fp.s) / g2))   // in the hand the ball only gets slower going back in time
                cur = Detection(f: f, x: b.p.x, y: b.p.y, s: fp.s, h: fp.h, area: 0, white: 0)
                back.append(cur)
                miss = 0
            } else {
                miss += 1
            }
        }
        return back
    }

    /// Points on the free-flight curve are flight; the rest are in the hand. Release is when the
    /// in-hand speed reaches the flight speed.
    private func classify(back: [Detection], pts: [Detection]) -> (flight: [Detection], hand: [Detection], relT: Double) {
        let k = Physics.k(dragPct: dragPct), t0 = pts[0].f
        let F = Physics.fit(pts.map { (t: Double($0.f - t0) / fps, s: $0.s) }, k: k)
        let tol = max(0.03, 2 * (F.rms ?? 0.015))
        var flight = pts, hand: [Detection] = [], inHand = false
        for b in back.sorted(by: { $0.f > $1.f }) {
            let t = Double(b.f - t0) / fps
            let res = F.off + Physics.flightX(F.v, t, k) - b.s
            if !inHand && abs(res) < tol { flight.insert(b, at: 0) } else { inHand = true; hand.append(b) }
        }
        var relT = 0.0
        if hand.count >= 3 {
            let f0 = flight[0].f
            let F2 = Physics.fit(flight.map { (t: Double($0.f - f0) / fps, s: $0.s) }, k: k)
            let H = hand.prefix(6).map { (t: Double($0.f - f0) / fps, h: $0.s) }
            let tLo = H.last!.t, dt = 0.2 / fps
            var t = H[0].t
            var found: Double? = nil
            while t <= 0 {
                let sp = (Physics.polyAt(H, t + dt / 2) - Physics.polyAt(H, t - dt / 2)) / dt
                if sp >= F2.v { found = t; break }
                t += dt
            }
            relT = found.map { max(tLo, min(0, $0)) } ?? H[0].t
        } else if let h0 = hand.first {
            relT = Double(h0.f - flight[0].f) / fps / 2
        }
        return (flight, hand.sorted { $0.f < $1.f }, relT)
    }

    /// The catch: the frame after the ball was last seen, confirmed by a large moving blob where it was headed.
    private func findCatch(_ pts: [Detection], bigs: [Int: [Detection]]) -> CatchInfo? {
        guard let c = calib, let L = pts.last else { return nil }
        let P = pts[max(0, pts.count - 4)]
        let gap = Double(max(1, L.f - P.f))
        let vs = (L.s - P.s) / gap, vh = (L.h - P.h) / gap
        let ps = L.s + vs, ph = L.h + vh
        var glove = false
        for f in (L.f + 1)...(L.f + 6) {
            for b in bigs[f] ?? [] where hypot(b.s - ps, b.h - ph) < 2.5 { glove = true }
        }
        return CatchInfo(f: L.f + 1, point: c.toPx(s: ps, h: ph), glove: glove || L.s > c.target - 4.5)
    }
}

// MARK: - Finding the rubber and plate

/// From the side, the rubber (6 in deep) and home plate (17 in deep) are white slivers at ground level,
/// 60 ft 6 in apart. Feed a few frames spread over a couple of seconds; the median removes anything moving.
/// Then the white, flat shapes are paired up and the pair whose sizes and spacing best fit a real mound wins.
final class MarkFinder {
    let width: Int, height: Int
    private let ds: Int, W: Int, H: Int
    private var ys: [[UInt8]] = [], cbs: [[UInt8]] = [], crs: [[UInt8]] = []

    init(width: Int, height: Int) {
        self.width = width; self.height = height
        ds = width > 960 ? 2 * Int((Double(width) / 1920).rounded(.up)) : 1   // even, so chroma lines up
        W = width / ds; H = height / ds
    }

    var count: Int { ys.count }

    func add(_ v: FrameView) {
        guard v.width == width, v.height == height else { return }
        var y = [UInt8](repeating: 0, count: W * H), cb = y, cr = y
        for Y in 0..<H {
            let sy = Y * ds
            for X in 0..<W {
                let sx = X * ds
                var acc = 0
                for dy in 0..<ds { for dx in 0..<ds { acc += Int(v.y[(sy + dy) * v.yStride + sx + dx]) } }
                y[Y * W + X] = UInt8(acc / (ds * ds))
                let uvi = (sy / 2) * v.uvStride + (sx / 2) * 2
                cb[Y * W + X] = v.uv[uvi]; cr[Y * W + X] = v.uv[uvi + 1]
            }
        }
        ys.append(y); cbs.append(cb); crs.append(cr)
    }

    func find() -> (rubber: Pt, plate: Pt)? {
        let n = ys.count, N = W * H
        guard n >= 3 else { return nil }
        var lum = [UInt8](repeating: 0, count: N), chroma = [Int](repeating: 0, count: N)
        var tmp = [UInt8](repeating: 0, count: n)
        func median(_ src: [[UInt8]], _ i: Int) -> UInt8 {
            for k in 0..<n { tmp[k] = src[k][i] }
            tmp.sort()
            return tmp[n / 2]
        }
        var hist = [Int](repeating: 0, count: 256)
        for i in 0..<N {
            let l = median(ys, i)
            lum[i] = l; hist[Int(l)] += 1
            chroma[i] = abs(Int(median(cbs, i)) - 128) + abs(Int(median(crs, i)) - 128)
        }
        var acc = 0, p995 = 255
        for v in stride(from: 255, through: 0, by: -1) { acc += hist[v]; if Double(acc) > Double(N) * 0.005 { p995 = v; break } }
        let th = max(150, Int(Double(p995) * 0.8))
        func white(_ i: Int) -> Bool { Int(lum[i]) >= th && chroma[i] < 30 }

        struct Blob { var x0: Int, x1: Int, y: Double, y1: Int, w: Int, h: Int }
        var seen = [Bool](repeating: false, count: N), blobs: [Blob] = []
        for i in 0..<N where !seen[i] && white(i) {
            var q = [i]; seen[i] = true
            var x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1, cnt = 0, sy = 0
            while let j = q.popLast() {
                let x = j % W, y = j / W
                cnt += 1; sy += y
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                for k in [j - 1, j + 1, j - W, j + W] {
                    if k < 0 || k >= N || seen[k] || abs(k % W - x) > 1 || !white(k) { continue }
                    seen[k] = true; q.append(k)
                }
            }
            let w = x1 - x0 + 1, h = y1 - y0 + 1
            if cnt >= 2 && w >= 2 && Double(w) >= 1.8 * Double(h) && Double(h) <= max(4, Double(H) * 0.02)
                && Double(w) < Double(W) * 0.1 && Double(y0) > Double(H) * 0.2 {
                blobs.append(Blob(x0: x0, x1: x1, y: Double(sy) / Double(cnt), y1: y1, w: w, h: h))
            }
        }
        var best: (score: Double, r: Blob, p: Blob, right: Bool)? = nil
        for r in blobs {
            for p in blobs where !(p.x0 == r.x0 && p.y1 == r.y1) {
                let dx = Double(p.x0 + p.x1) / 2 - Double(r.x0 + r.x1) / 2, dy = p.y - r.y, adx = abs(dx)
                if adx < Double(W) * 0.3 || abs(dy) > 0.15 * adx || Double(p.w) < Double(r.w) * 1.2 { continue }
                let D = hypot(dx, dy)
                let er = log(Double(r.w) / (0.0083 * D)), ep = log(Double(p.w) / (0.0235 * D))
                let tilt = (dy / adx) / 0.05
                let score = er * er + ep * ep + tilt * tilt * 0.3
                if best == nil || score < best!.score { best = (score, r, p, dx > 0) }
            }
        }
        guard let b = best, b.score <= 2.5 else { return nil }
        let s = Double(ds)
        let rx = b.right ? Double(b.r.x1 + 1) : Double(b.r.x0), px = b.right ? Double(b.p.x1 + 1) : Double(b.p.x0)
        return (Pt(x: rx * s, y: Double(b.r.y1 + 1) * s), Pt(x: px * s, y: Double(b.p.y1 + 1) * s))
    }
}
