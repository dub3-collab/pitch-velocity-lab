// BehindCore.swift
// Run and ride from a camera behind the mound (or behind the catcher), looking down the mound-to-plate line.
//
// Calibration is four points: both front corners of the rubber (24 in apart) and both front corners of home plate
// (17 in apart). Their widths in pixels give the scale at two known depths, and in a pinhole camera 1/scale grows in a
// straight line with depth. The ball's size in the picture then gives its depth, and its position gives its
// side-to-side and up-down position in feet. Run (horizontal break) and ride (induced vertical break) come from the
// curve of those positions over time, the way Trackman defines them.
// The same algorithm runs in the web app (index.html, "behind the mound" setup).

import Foundation

struct BehindCalibration: Codable, Equatable {
    var rubber: [Pt]     // two front corners of the rubber
    var plate: [Pt]      // two front corners of home plate (the 17 in edge)
    var width: Int
    var height: Int

    var isValid: Bool { rubber.count == 2 && plate.count == 2 && geo != nil }

    struct Geo {
        let a: Double, b: Double, sr: Double, sp: Double
        let mr: Pt, mp: Pt, cx: Double, cy: Double
        let fromPitcher: Bool
        let moundFt: Double
        private var side: Double { fromPitcher ? 1 : -1 }
        func inv(_ d: Double) -> Double { a + b * d }
        private var XA: Double { (mr.x - cx) * a }
        private var XB: Double { (mp.x - cx) * inv(PLATE_FRONT) }
        private var YA: Double { (mr.y - cy) * a }
        private var YB: Double { (mp.y - cy) * inv(PLATE_FRONT) }
        func Xc(_ d: Double) -> Double { XA + (XB - XA) * d / PLATE_FRONT }
        func Yc(_ d: Double) -> Double { YA + (YB - YA) * d / PLATE_FRONT }
        func mound(_ d: Double) -> Double { moundFt * max(0, 1 - d / PLATE_FRONT) }
        /// Depth from the rubber, in feet, of a ball this many pixels across.
        func depth(dia: Double) -> Double { (BALL_FT / dia - a) / b }
        /// Feet to the pitcher's right (from behind the mound) and feet above plate level.
        func field(_ x: Double, _ y: Double, _ d: Double) -> (X: Double, Y: Double) {
            let iv = inv(d)
            return (side * ((x - cx) * iv - Xc(d)), Yc(d) - (y - cy) * iv + mound(d))
        }
        func toImage(X: Double, Y: Double, d: Double) -> Pt {
            let iv = inv(d)
            return Pt(x: cx + (side * X + Xc(d)) / iv, y: cy + (Yc(d) + mound(d) - Y) / iv)
        }
    }

    var geo: Geo? { geo(moundInches: 10) }

    func geo(moundInches: Double) -> Geo? {
        guard rubber.count == 2, plate.count == 2 else { return nil }
        let wr = hypot(rubber[0].x - rubber[1].x, rubber[0].y - rubber[1].y)
        let wp = hypot(plate[0].x - plate[1].x, plate[0].y - plate[1].y)
        guard wr > 4, wp > 4, abs(wr - wp) > 2 else { return nil }
        let sr = wr / 2, sp = wp / (17.0 / 12)
        let a = 1 / sr, b = (1 / sp - 1 / sr) / PLATE_FRONT
        let mr = Pt(x: (rubber[0].x + rubber[1].x) / 2, y: (rubber[0].y + rubber[1].y) / 2)
        let mp = Pt(x: (plate[0].x + plate[1].x) / 2, y: (plate[0].y + plate[1].y) / 2)
        return Geo(a: a, b: b, sr: sr, sp: sp, mr: mr, mp: mp, cx: Double(width) / 2, cy: Double(height) / 2,
                   fromPitcher: sr > sp, moundFt: moundInches / 12)
    }
}

/// One ball sighting. Positions in full-image pixels; `fl` is the ball's brightness-weighted area in full pixels.
struct BehindBlob {
    var f: Int
    var x: Double
    var y: Double
    var dia: Double
    var fl: Double
    var bgL: Double
    var pkM: Double
    var white: Double
}

struct BehindResult {
    var points: [BehindBlob]
    var metrics: BehindMetrics
    var path: [Pt]        // fitted path, image pixels, release to plate
}

/// Measured values. Sides are to the pitcher's right (positive) as seen from behind the mound; the app flips them for
/// a left-hander so that positive means arm side.
struct BehindMetrics: Codable, Equatable {
    var velo: Double            // mph at release (3D)
    var plateVelo: Double       // mph
    var timeToPlate: Double     // s
    var run: Double             // in, horizontal break, pitcher's right positive
    var ride: Double            // in, induced vertical break
    var releaseSide: Double     // ft from the rubber's center, pitcher's right positive
    var releaseHeight: Double   // ft above plate level
    var plateSide: Double       // ft, pitcher's right positive
    var plateHeight: Double     // ft
    var vaa: Double             // degrees
    var points: Int
    var scatterIn: Double
    var spanFt: Double
}

final class BehindDetector {
    private final class Frame {
        var f = -1
        var t = 0.0
        var g: [UInt8]
        var wh: [UInt8]
        init(size: Int) { g = [UInt8](repeating: 0, count: size); wh = [UInt8](repeating: 0, count: size) }
    }
    private final class Chain {
        var pts: [BehindBlob]
        var vx: Double, vy: Double
        var done = false
        init(_ pts: [BehindBlob], _ vx: Double, _ vy: Double) { self.pts = pts; self.vx = vx; self.vy = vy }
    }

    let fps: Double
    var dragPct = 8.0
    var avgExtension = 6.0
    var moundInches = 10.0
    var debug = false
    private(set) var calib: BehindCalibration?
    private var geo: BehindCalibration.Geo?

    // crop: full-image origin, 2x downscaled size
    private var x0 = 0, y0 = 0, W = 0, H = 0
    private var diaMax = 0.0     // biggest ball, crop pixels
    private var K = 4            // frames before and after used to cancel the background
    private var ring: [Frame] = []
    private var ringHead = 0, ringCount = 0
    private let ringSize = 64
    private var t0: Double?
    private var lastF = -1
    private var holdUntil = -Double.infinity

    private var chains: [Chain] = []
    private var seeds: [BehindBlob] = []
    private var best: Chain?
    private var stopAt = Int.max
    private var idleSince = 0

    var onPitch: ((BehindResult) -> Void)?
    /// Test hook: every frame's ball candidates.
    var onCandidates: ((Int, [BehindBlob]) -> Void)?

    init(fps: Double) { self.fps = fps; K = max(2, Int((0.045 * fps).rounded())) }

    func setCalibration(_ c: BehindCalibration?) {
        calib = c; ring = []; ringCount = 0; ringHead = 0; resetScanner()
        guard let c = c, let g = c.geo(moundInches: moundInches) else { geo = nil; return }
        geo = g
        let sN = max(g.sr, g.sp)
        let xs = (c.rubber + c.plate).map { $0.x }, ys = (c.rubber + c.plate).map { $0.y }
        var xa = Int(floor(xs.min()! - 4.5 * sN)), xb = Int(ceil(xs.max()! + 4.5 * sN))
        // the ball flies at most about 8 ft above the marks
        var ya = Int(floor(min(g.mr.y - 8.5 * g.sr, g.mp.y - 8.5 * g.sp))), yb = Int(ceil(ys.max()! + 0.5 * sN))
        xa = max(0, xa) & ~1; ya = max(0, ya) & ~1
        xb = min(c.width - 2, xb); yb = min(c.height - 2, yb)
        x0 = xa; y0 = ya
        W = max(8, (xb - xa) / 2); H = max(8, (yb - ya) / 2)
        let dNear = g.fromPitcher ? 3.0 : PLATE_FRONT - 3
        diaMax = BALL_FT / g.inv(dNear) / 2 * 1.3
        ring = (0..<ringSize).map { _ in Frame(size: W * H) }
    }

    func resetScanner() { chains = []; seeds = []; best = nil; stopAt = Int.max }

    private func frame(at back: Int) -> Frame? {
        guard back < ringCount else { return nil }
        return ring[(ringHead - 1 - back + ringSize * 2) % ringSize]
    }

    func process(_ v: FrameView, time: Double) {
        guard let c = calib, geo != nil, !ring.isEmpty, v.width == c.width, v.height == c.height else { return }
        if t0 == nil { t0 = time }
        let f = Int(((time - t0!) * fps).rounded())
        guard f > lastF else { return }
        lastF = f
        let slot = ring[ringHead]
        slot.f = f; slot.t = time
        let W = self.W, H = self.H, x0 = self.x0, y0 = self.y0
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

        // frame M is K frames old; A is K before it and B (the newest) K after it
        guard ringCount > 2 * K, time > holdUntil, let A = frame(at: 2 * K), let M = frame(at: K), let B = frame(at: 0),
              abs(M.f - A.f - K) <= 2, abs(B.f - M.f - K) <= 2 else { return }   // allows a dropped frame or two
        let cands = blobs(A, M, B)
        onCandidates?(M.f, cands)
        step(M.f, cands)
        if let b = best, M.f >= stopAt {
            finish(b, now: time)
        } else if best == nil, M.f - idleSince > Int(fps * 20) {
            idleSince = M.f; resetScanner()
        }
    }

    func flush() { if let b = best { finish(b, now: -Double.infinity) } }

    private func finish(_ b: Chain, now: Double) {
        // A track that does not fit a real pitch (speed, length, scatter) is dropped and the next best one is tried.
        if let r = BehindDetector.fit(b.pts, geo: geo!, fps: fps, dragPct: dragPct, avgExtension: avgExtension),
           r.metrics.velo > 50, r.metrics.velo < 112, r.metrics.spanFt >= 12, r.metrics.scatterIn < 6 {
            resetScanner()
            holdUntil = now + 0.3
            onPitch?(r)
            return
        }
        chains.removeAll { $0 === b }
        best = nil; stopAt = Int.max
        for ch in chains where good(ch) && (best == nil || ch.pts.count > best!.pts.count) { best = ch }
        if let nb = best, nb.done { finish(nb, now: now) }
    }

    // What changed in frame M compared with frames K before and K after.
    private func blobs(_ A: Frame, _ M: Frame, _ B: Frame) -> [BehindBlob] {
        let n = W * H
        var m = [UInt8](repeating: 0, count: n)
        var sum = 0
        for i in 0..<n {
            let b = Int(M.g[i]), v = min(abs(b - Int(A.g[i])), abs(b - Int(B.g[i])))
            m[i] = UInt8(v); sum += v
        }
        let th = max(14, Int(Double(sum) / Double(n) * 5 + 8))
        var seen = [Bool](repeating: false, count: n)
        var out: [BehindBlob] = []
        var stack: [Int] = []
        let aMax = Int(diaMax * diaMax * 1.2 + 20)
        for i in W..<(n - W) where !seen[i] && Int(m[i]) >= th {
            stack.removeAll(keepingCapacity: true); stack.append(i); seen[i] = true
            var cnt = 0, sx = 0.0, sy = 0.0, sw = 0.0, ws = 0.0
            var bx0 = Int.max, bx1 = -1, by0 = Int.max, by1 = -1
            while let j = stack.popLast() {
                let x = j % W, y = j / W, wt = Double(m[j])
                cnt += 1; sx += Double(x) * wt; sy += Double(y) * wt; sw += wt; ws += Double(M.wh[j])
                bx0 = min(bx0, x); bx1 = max(bx1, x); by0 = min(by0, y); by1 = max(by1, y)
                if cnt > aMax * 3 { break }
                for nj in [j - 1, j + 1, j - W, j + W] where nj >= 0 && nj < n && !seen[nj] && Int(m[nj]) >= th {
                    seen[nj] = true; stack.append(nj)
                }
            }
            if cnt < 1 || cnt > aMax || Double(bx1 - bx0) > diaMax * 1.6 + 3 || Double(by1 - by0) > diaMax * 1.6 + 3 { continue }
            // Size from brightness: how much brighter than the background the window is, divided by the ball's own
            // brightness above the background. Downscaling keeps this sum, so small balls keep their true size.
            let cxp = sx / sw, cyp = sy / sw, R = Double(max(bx1 - bx0, by1 - by0)) / 2 + 2
            let rIn = max(0.75, 0.5 * sqrt(Double(cnt) / .pi))
            var fl = 0.0, na = 0.0, ring = 0.0, nr = 0.0, ringB = 0.0, pkS = 0.0, pkN = 0.0
            let ya = max(0, Int(cyp - R - 1)), yb = min(H - 1, Int(cyp + R + 1))
            let xa = max(0, Int(cxp - R - 1)), xb = min(W - 1, Int(cxp + R + 1))
            if ya <= yb && xa <= xb {
                for y in ya...yb { for x in xa...xb {
                    let j = y * W + x, bgp = Double(min(A.g[j], B.g[j])), v = Double(M.g[j]) - bgp
                    let r = hypot(Double(x) - cxp, Double(y) - cyp)
                    if r <= R { fl += v; na += 1; if r <= rIn { pkS += Double(M.g[j]); pkN += 1 } }
                    else if r <= R + 1.5 { ring += v; ringB += bgp; nr += 1 }
                } }
            }
            let ringM = nr > 0 ? ring / nr : 0, bgL = nr > 0 ? ringB / nr : 0
            let pkM = pkN > 0 ? pkS / pkN : Double(M.g[Int(cyp) * W + Int(cxp)])
            fl = max(1, fl - ringM * na) * 4     // to full-image pixels
            let con = max(20, pkM - bgL)
            out.append(BehindBlob(f: M.f, x: Double(x0) + cxp * 2 + 1, y: Double(y0) + cyp * 2 + 1,
                                  dia: 2 * sqrt(fl / con / .pi), fl: fl, bgL: bgL, pkM: pkM, white: ws / Double(cnt)))
        }
        out.sort { $0.white > $1.white }
        if out.count > 40 { out.removeLast(out.count - 40) }
        return out
    }

    private var minPts: Int { max(8, Int((0.1 * fps).rounded())) }

    /// A pitch seen end-on shrinks (or grows) steadily: 1/size runs in a near-straight line with time.
    private func good(_ ch: Chain) -> Bool {
        let P = ch.pts
        guard P.count >= minPts else { return false }
        let a = P.prefix(3).reduce(0) { $0 + $1.dia } / 3, z = P.suffix(3).reduce(0) { $0 + $1.dia } / 3
        guard abs(log(a / z)) >= log(1.6) else { return false }
        let n = Double(P.count), mt = P.reduce(0) { $0 + Double($1.f) } / n, mi = P.reduce(0) { $0 + 1 / $1.dia } / n
        var sxy = 0.0, sxx = 0.0, syy = 0.0
        for p in P { let dx = Double(p.f) - mt, dy = 1 / p.dia - mi; sxy += dx * dy; sxx += dx * dx; syy += dy * dy }
        return abs(sxy) / sqrt(sxx * syy + 1e-12) > 0.85
    }

    private func step(_ f: Int, _ cands: [BehindBlob]) {
        var used = Set<Int>()
        for ch in chains.sorted(by: { $0.pts.count > $1.pts.count }) where !ch.done {
            let L = ch.pts.last!, gap = Double(f - L.f)
            let px = L.x + ch.vx * gap, py = L.y + ch.vy * gap, tol = max(3, 0.6 * L.dia) + 1.5 * gap
            var bi = -1, bd = tol
            for (i, c) in cands.enumerated() where !used.contains(i) {
                let r = c.dia / L.dia
                if r < 0.6 || r > 1.6 { continue }
                let d = hypot(c.x - px, c.y - py)
                if d < bd { bd = d; bi = i }
            }
            if bi >= 0 {
                used.insert(bi)
                let c = cands[bi], vx = (c.x - L.x) / gap, vy = (c.y - L.y) / gap, sm = ch.pts.count > 3
                ch.vx = sm ? ch.vx * 0.6 + vx * 0.4 : vx; ch.vy = sm ? ch.vy * 0.6 + vy * 0.4 : vy
                ch.pts.append(c)
            } else if Int(gap) > max(3, Int((0.02 * fps).rounded())) {
                ch.done = true
            }
        }
        var taken = Set<Int>()
        for (si, sd) in seeds.enumerated() {
            let gap = Double(f - sd.f)
            for (i, c) in cands.enumerated() where !used.contains(i) {
                let r = c.dia / sd.dia, d = hypot(c.x - sd.x, c.y - sd.y)
                if r > 0.65 && r < 1.5 && d > 0.3 * gap && d < max(5, 1.4 * sd.dia) * gap {
                    used.insert(i); taken.insert(si)
                    chains.append(Chain([sd, c], (c.x - sd.x) / gap, (c.y - sd.y) / gap))
                    break
                }
            }
        }
        seeds = seeds.enumerated().filter { !taken.contains($0.offset) && f - $0.element.f < 2 }.map { $0.element }
            + cands.enumerated().filter { !used.contains($0.offset) }.map { $0.element }
        if seeds.count > 120 { seeds.removeFirst(seeds.count - 120) }
        chains = chains.filter { !$0.done || good($0) }
        if chains.count > 200 { chains = Array(chains.sorted { $0.pts.count > $1.pts.count }.prefix(200)) }
        for ch in chains where good(ch) && (best == nil || ch.pts.count > best!.pts.count) { best = ch }
        if let b = best { if !b.done { stopAt = Int.max } else if stopAt == Int.max { stopAt = f + Int((0.1 * fps).rounded()) } }
    }

    /// Depth over time from the ball's size (near, big views count most), then side and height over time.
    static func fit(_ pts: [BehindBlob], geo G: BehindCalibration.Geo, fps C: Double, dragPct: Double, avgExtension: Double) -> BehindResult? {
        guard pts.count >= 6 else { return nil }
        let k = Physics.k(dragPct: dragPct)
        let bigs = pts.filter { $0.dia >= 9 }.map { $0.pkM }.sorted()
        let ballL = bigs.isEmpty ? (pts.map { $0.pkM }.max() ?? 200) : bigs[bigs.count / 2]
        let t0 = pts[0].f
        struct P { var b: BehindBlob; var dia: Double; var t: Double; var dm: Double; var w: Double }
        var Ps: [P] = pts.map { b in
            let dia = 2 * sqrt(b.fl / max(15, ballL - b.bgL) / .pi)
            return P(b: b, dia: dia, t: Double(b.f - t0) / C, dm: G.depth(dia: dia), w: pow(dia, 4))
        }.filter { $0.dm > -6 && $0.dm < 75 }
        var v = 0.0, off = 0.0, fitted = false
        for _ in 0..<3 {
            guard Ps.count >= 6 else { break }
            let Wt = Ps.reduce(0) { $0 + $1.w }
            func sse(_ v: Double) -> (Double, Double) {
                let o = Ps.reduce(0) { $0 + $1.w * ($1.dm - Physics.flightX(v, $1.t, k)) } / Wt
                return (Ps.reduce(0) { $0 + $1.w * pow($1.dm - Physics.flightX(v, $1.t, k) - o, 2) }, o)
            }
            var lo = 50 * FT_PER_MPH, hi = 115 * FT_PER_MPH
            for _ in 0..<70 {
                let m1 = lo + (hi - lo) / 3, m2 = hi - (hi - lo) / 3
                if sse(m1).0 < sse(m2).0 { hi = m2 } else { lo = m1 }
            }
            v = (lo + hi) / 2; off = sse(v).1; fitted = true
            let r = Ps.map { abs($0.dm - off - Physics.flightX(v, $0.t, k)) * $0.dia * $0.dia }
            let med = r.sorted()[r.count / 2]
            let keep = zip(Ps, r).filter { $0.1 <= max(4 * med, 1e-6) }.map { $0.0 }
            if keep.count == Ps.count { break }
            Ps = keep
        }
        guard fitted, Ps.count >= 6 else { return nil }
        let depth = { (t: Double) in off + Physics.flightX(v, t, k) }
        let xy = Ps.map { p -> (t: Double, X: Double, Y: Double) in let q = G.field(p.b.x, p.b.y, depth(p.t)); return (p.t, q.X, q.Y) }
        let cX = Physics.polyCoef(xy.map { (t: $0.t, h: $0.X) }), cY = Physics.polyCoef(xy.map { (t: $0.t, h: $0.Y) })
        func c(_ a: [Double], _ i: Int) -> Double { i < a.count ? a[i] : 0 }
        func at(_ a: [Double], _ t: Double) -> Double { c(a, 0) + c(a, 1) * t + c(a, 2) * t * t }
        func vel(_ a: [Double], _ t: Double) -> Double { c(a, 1) + 2 * c(a, 2) * t }
        let ext = min(max(avgExtension, 3), 9), xr = ext - off, tr = (exp(k * xr) - 1) / (k * v)
        let vRel = v * exp(-k * xr), dA = PLATE_FRONT - ext, T = (exp(k * dA) - 1) / (k * vRel), tp = tr + T
        var ss = 0.0
        for p in xy { ss += pow(p.X - at(cX, p.t), 2) + pow(p.Y - at(cY, p.t), 2) }
        let rms = sqrt(ss / Double(max(1, 2 * xy.count - 6)))
        let vPlate = vRel * exp(-k * dA)
        let m = BehindMetrics(
            velo: sqrt(vRel * vRel + pow(vel(cX, tr), 2) + pow(vel(cY, tr), 2)) / FT_PER_MPH,
            plateVelo: vPlate / FT_PER_MPH, timeToPlate: T,
            run: c(cX, 2) * T * T * 12, ride: (c(cY, 2) + 32.174 / 2) * T * T * 12,
            releaseSide: at(cX, tr), releaseHeight: at(cY, tr), plateSide: at(cX, tp), plateHeight: at(cY, tp),
            vaa: atan2(vel(cY, tp), vPlate) * 180 / .pi, points: Ps.count, scatterIn: rms * 12,
            spanFt: depth(Ps.last!.t) - depth(Ps.first!.t))
        let path = (0...30).map { i -> Pt in
            let t = tr + (tp - tr) * Double(i) / 30
            return G.toImage(X: at(cX, t), Y: at(cY, t), d: depth(t))
        }
        return BehindResult(points: Ps.map { $0.b }, metrics: m, path: path)
    }
}
