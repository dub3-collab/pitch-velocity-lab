import Foundation

// Radar mode: a live pitch speed reading from any angle, holding the phone in the hand. No rubber or plate marks
// and no distance needed.
//  1. Steady the picture: each frame is matched to the one before on textured background patches, as a turn of
//     the phone (three angles), which moves every pixel exactly, even at the edges of a wide lens.
//  2. Find the ball: each frame is compared with a background made from frames 0.05 and 0.1 s before and after it,
//     lined up with the shake taken out. Small bright moving blobs are linked into tracks.
//  3. Size gives depth: the ball is 2.9 in, so its size in pixels and the lens's field of view give its distance.
//     With the direction to each point this gives the ball's path in 3D and its speed, from any angle.
// This is a port of radar-core.js in the web app; both are tested on the same clips.

struct RadarMetrics {
    var velo: Double            // mph at release
    var span: Double            // ft of flight seen, release to catch (or to where the ball was lost)
    var points: Int
    var ext: Double?            // extension, ft, only when the catch was seen and a 60.5 ft mound is assumed
    var catchSeen: Bool
    var firstFrame: Int
    var lastFrame: Int
    var path: [(x: Double, y: Double)]   // steadied full-res pixels of the reference view (for drawing)
}

final class RadarDetector {
    // settings
    let W: Int, H: Int, w: Int, h: Int
    let fps: Double
    var F: Double                         // focal length in full-res pixels (from the lens's field of view)
    var dragPct = 8.0
    var avgExtension = 6.2
    var onPitch: ((RadarMetrics) -> Void)?
    private(set) var count = 0
    var debug = false
    var tm = [Double](repeating: 0, count: 5)

    // frames
    private final class Frame {
        var f = -1
        var g: [UInt8]       // full-res luma
        var hg: [UInt8]      // half-res luma
        var hw: [UInt8]      // half-res: luma where the colour is white/grey, else 0
        var A = [Double](repeating: 0, count: 9)
        init(W: Int, H: Int, w: Int, h: Int) { g = [UInt8](repeating: 0, count: W * H); hg = [UInt8](repeating: 0, count: w * h); hw = [UInt8](repeating: 0, count: w * h) }
    }
    private var ring: [Frame] = []
    private var keepW: [[UInt8]] = []      // whiteness of older frames, for following the ball back to the hand
    private var keepF: [Int] = []
    private var As: [Int: [Double]] = [:]
    private var n = 0
    private let offs: [Int]
    private let lag: Int
    private var lastW = [0.0, 0.0, 0.0]
    private var K: [Double] = [], Ki: [Double] = [], S: [Double] = [], Si: [Double] = []
    private var chains: [Chain] = []
    private var evalAt = 0
    private var lastEnd = -1
    private var k: Double { -log(1 - dragPct / 100) / 55 }
    private var maxBallArea = 12.0

    final class Cand {
        var f: Int, xi: Double, yi: Double, x: Double, y: Double, n: Int, pk: Double, white: Double
        var flux = 0.0, bgL = 0.0, core = 0.0
        var pix: [Float] = []
        var measured = false
        var dProf = 0.0
        init(f: Int, xi: Double, yi: Double, x: Double, y: Double, n: Int, pk: Double, white: Double) {
            self.f = f; self.xi = xi; self.yi = yi; self.x = x; self.y = y; self.n = n; self.pk = pk; self.white = white
        }
    }
    final class Chain { var p: [Cand]; var closed = false; var dead = false; var sched = false; init(_ c: Cand) { p = [c] } }

    init(width: Int, height: Int, fps: Double, focal: Double) {
        W = width; H = height; w = width / 2; h = height / 2; self.fps = fps; F = focal
        let a = max(2, Int((0.05 * fps).rounded())), b = max(a + 1, Int((0.1 * fps).rounded()))
        offs = [-b, -a, a, b]; lag = b
        for _ in 0..<(2 * lag + 6) { ring.append(Frame(W: W, H: H, w: w, h: h)) }
        setFocal(focal)
    }

    func setFocal(_ f: Double) {
        F = f
        let Fh = F / 2, cxh = (Double(W) / 2 - 0.5) / 2, cyh = (Double(H) / 2 - 0.5) / 2
        K = [Fh, 0, cxh, 0, Fh, cyh, 0, 0, 1]; Ki = M3.inv(K)
        S = [2, 0, 0.5, 0, 2, 0.5, 0, 0, 1]; Si = M3.inv(S)
    }

    func reset() {
        chains = []; As = [:]; keepW = []; keepF = []; n = 0; evalAt = 0; lastEnd = -1; lastW = [0, 0, 0]; tStart = nil; lastF = -1; lastC = -1
        for r in ring { r.f = -1 }
    }

    /// The frame nearest to f (within 2), for background frames when some were dropped.
    private func near(_ f: Int) -> Frame? { frame(f) ?? frame(f - 1) ?? frame(f + 1) ?? frame(f - 2) ?? frame(f + 2) }
    private func frame(_ f: Int) -> Frame? { if f < 0 { return nil }; let r = ring[((f % ring.count) + ring.count) % ring.count]; return r.f == f ? r : nil }

    // MARK: feed

    private var tStart: Double?
    private var lastF = -1, lastC = -1

    /// Feed one camera frame (NV12, full range) with its time in seconds. Frames the phone dropped are allowed:
    /// each frame is placed by its time.
    func process(_ v: FrameView, time: Double) {
        guard v.width == W, v.height == H else { return }
        let t0 = Date()
        if tStart == nil { tStart = time }
        let f = Int(((time - tStart!) * fps).rounded())
        guard f > lastF else { return }
        let prevF = lastF
        lastF = f; n = f + 1
        let fr = ring[f % ring.count]
        fr.f = f
        // luma, half-res luma and whiteness
        fr.g.withUnsafeMutableBufferPointer { g in
            for yy in 0..<H { (g.baseAddress! + yy * W).update(from: v.y + yy * v.yStride, count: W) }
        }
        let w = self.w, h = self.h
        fr.hg.withUnsafeMutableBufferPointer { hgb in
            fr.hw.withUnsafeMutableBufferPointer { hwb in
                let hg = hgb.baseAddress!, hw = hwb.baseAddress!
                DispatchQueue.concurrentPerform(iterations: 6) { part in
                for yy in (part * h / 6)..<((part + 1) * h / 6) {
                    let r0 = v.y + 2 * yy * v.yStride, r1 = r0 + v.yStride, uv = v.uv + yy * v.uvStride, o = yy * w
                    for xx in 0..<w {
                        let X = 2 * xx
                        let val = (Int(r0[X]) + Int(r0[X + 1]) + Int(r1[X]) + Int(r1[X + 1]) + 2) >> 2
                        hg[o + xx] = UInt8(val)
                        let sat = abs(Int(uv[X]) - 128) + abs(Int(uv[X + 1]) - 128)
                        hw[o + xx] = sat < 30 ? UInt8(val) : 0
                    }
                }
                }
            }
        }
        let t1 = Date(); tm[0] += t1.timeIntervalSince(t0)
        var A: [Double] = [1, 0, 0, 0, 1, 0, 0, 0, 1]
        if prevF >= 0, let prev = frame(prevF) { A = M3.mul(prev.A, align(prev.hg, fr.hg)) }
        fr.A = A; As[f] = A
        let t2 = Date(); tm[1] += t2.timeIntervalSince(t1)
        if debug && f < 3 { print("f", f, "K", K, "A", A) }
        keepW.append(fr.hw); keepF.append(f)
        let keepN = Int(1.0 * fps)
        if keepW.count > keepN { keepW.removeFirst(keepW.count - keepN); keepF.removeFirst(keepF.count - keepN) }
        As.removeValue(forKey: f - keepN)
        // detect every frame that now has its later background frames (some may be missing if frames were dropped)
        let cEnd = f - lag
        if cEnd >= lag {
            for c in max(lastC + 1, cEnd - 6)...cEnd where frame(c) != nil {
                detect(c); let t3 = Date(); tm[2] += t3.timeIntervalSince(t2); check(c); tm[3] += Date().timeIntervalSince(t3)
            }
            lastC = cEnd
        }
    }

    // MARK: steadying

    private func align(_ prev: [UInt8], _ cur: [UInt8]) -> [Double] {
        let S = 6, PS = 16, GX = 10, GY = 6
        let cx = Double(w) / 2, cy = Double(h) / 2
        var cand: [(x0: Int, y0: Int, t: Double)] = []
        cur.withUnsafeBufferPointer { c in
            for gy in 0..<GY { for gx in 0..<GX {
                let fx: Double = (Double(gx) + 0.5) * Double(w) / Double(GX) - Double(PS) / 2
                let fy: Double = (Double(gy) + 0.5) * Double(h) / Double(GY) - Double(PS) / 2
                let x0 = Int(fx.rounded()), y0 = Int(fy.rounded())
                let lim = S + 6
                if x0 < lim || y0 < lim || x0 + PS + lim >= w || y0 + PS + lim >= h { continue }
                var t = 0
                for y in y0..<(y0 + PS) {
                    let r = y * w
                    for x in x0..<(x0 + PS) {
                        let v0 = Int(c[r + x]), v1 = Int(c[r + x + 1]), v2 = Int(c[r + x + w])
                        t += abs(v0 - v1) + abs(v0 - v2)
                    }
                }
                cand.append((x0, y0, Double(t) / Double(PS * PS)))
            } }
        }
        cand.sort { $0.t > $1.t }
        let H0 = M3.mul(K, M3.mul(M3.rot(lastW), Ki)), q0 = M3.ap(H0, cx, cy)
        let px0 = Int((q0.0 - cx).rounded()), py0 = Int((q0.1 - cy).rounded())
        let use = Array(cand.prefix(24).filter { $0.t >= 3 })
        var found = [(X: Double, Y: Double, tx: Double, ty: Double)?](repeating: nil, count: use.count)
        let side = 2 * S + 1
        prev.withUnsafeBufferPointer { pv in cur.withUnsafeBufferPointer { cu in
            let pvb = pv.baseAddress!, cub = cu.baseAddress!
            found.withUnsafeMutableBufferPointer { fb in
                let fbb = fb.baseAddress!
                DispatchQueue.concurrentPerform(iterations: use.count) { qi in
                    let q = use[qi]
                    var E = [Int](repeating: 0, count: side * side)
                    var best = Int.max, bx = 0, by = 0
                    for oy in -S...S { for ox in -S...S {
                        let dx = px0 + ox, dy = py0 + oy
                        var s = 0
                        for y in q.y0..<(q.y0 + PS) { let r = y * self.w, r2 = (y + dy) * self.w + dx
                            for x in q.x0..<(q.x0 + PS) { s += abs(Int(cub[r + x]) - Int(pvb[r2 + x])) } }
                        E[(oy + S) * side + ox + S] = s
                        if s < best { best = s; bx = ox; by = oy }
                    } }
                    if abs(bx) == S || abs(by) == S { return }
                    func at(_ ox: Int, _ oy: Int) -> Double { Double(E[(oy + S) * side + ox + S]) }
                    func sub(_ a: Double, _ b: Double, _ c: Double) -> Double { let d = a - 2 * b + c; return d > 0 ? max(-0.5, min(0.5, (a - c) / (2 * d))) : 0 }
                    let sx = Double(bx) + sub(at(bx - 1, by), at(bx, by), at(bx + 1, by))
                    let sy = Double(by) + sub(at(bx, by - 1), at(bx, by), at(bx, by + 1))
                    let X = Double(q.x0) + Double(PS - 1) / 2, Y = Double(q.y0) + Double(PS - 1) / 2
                    fbb[qi] = (X, Y, X + Double(px0) + sx, Y + Double(py0) + sy)
                }
            }
        } }
        let pts = found.compactMap { $0 }
        if pts.count < 4 { return H0 }
        func pred(_ wv: [Double], _ p: (X: Double, Y: Double, tx: Double, ty: Double)) -> (Double, Double) {
            M3.ap(M3.mul(K, M3.mul(M3.rot(wv), Ki)), p.X, p.Y)
        }
        var wv = lastW
        for it in 0..<6 {
            let res = pts.map { p -> Double in let q = pred(wv, p); return hypot(q.0 - p.tx, q.1 - p.ty) }
            let md = res.sorted()[res.count / 2]
            var inl = zip(pts, res).filter { $0.1 < max(it < 2 ? 1.5 : 0.6, 2.5 * md) }.map { $0.0 }
            if inl.count < 3 { inl = pts }
            var JtJ = [[Double]](repeating: [0, 0, 0], count: 3), Jtr = [0.0, 0, 0]
            let e = 1e-6
            for p in inl {
                let q = pred(wv, p), ra = p.tx - q.0, rb = p.ty - q.1
                var J: [(Double, Double)] = []
                for kk in 0..<3 { var w2 = wv; w2[kk] += e; let q2 = pred(w2, p); J.append(((q2.0 - q.0) / e, (q2.1 - q.1) / e)) }
                for r in 0..<3 { Jtr[r] += J[r].0 * ra + J[r].1 * rb; for c in 0..<3 { JtJ[r][c] += J[r].0 * J[c].0 + J[r].1 * J[c].1 } }
            }
            for r in 0..<3 { JtJ[r][r] += 1e-3 }
            guard let d = Lin.solve(JtJ, Jtr) else { break }
            for kk in 0..<3 { wv[kk] += d[kk] }
            if hypot(hypot(d[0], d[1]), d[2]) < 1e-7 { break }
        }
        if !wv.allSatisfy({ $0.isFinite && abs($0) < 0.2 }) { return H0 }   // a failed fit: keep the last turn
        lastW = wv
        return M3.mul(K, M3.mul(M3.rot(wv), Ki))
    }

    // MARK: detection

    private func detect(_ c: Int) {
        guard let M = frame(c) else { return }
        let others = offs.compactMap { near(c + $0) }
        guard others.count == 4 else { return }
        let Gs = others.map { M3.mul(M3.inv($0.A), M.A) }
        var d = [Int16](repeating: 0, count: w * h)
        let rows = h - 2, chunks = 8
        var sums = [Double](repeating: 0, count: chunks), cnts = [Int](repeating: 0, count: chunks)
        let w = self.w, h = self.h
        M.hg.withUnsafeBufferPointer { mh in
        others[0].hg.withUnsafeBufferPointer { o0 in others[1].hg.withUnsafeBufferPointer { o1 in
        others[2].hg.withUnsafeBufferPointer { o2 in others[3].hg.withUnsafeBufferPointer { o3 in
            let ob = [o0.baseAddress!, o1.baseAddress!, o2.baseAddress!, o3.baseAddress!], mb = mh.baseAddress!
            d.withUnsafeMutableBufferPointer { db in
                let dbb = db.baseAddress!
                sums.withUnsafeMutableBufferPointer { sb in cnts.withUnsafeMutableBufferPointer { cb in
                    let sbb = sb.baseAddress!, cbb = cb.baseAddress!
                    let gflat = Gs.flatMap { $0 }
                    gflat.withUnsafeBufferPointer { gbp in
                    let gp = gbp.baseAddress!
                    let p0 = ob[0], p1 = ob[1], p2 = ob[2], p3 = ob[3]
                    DispatchQueue.concurrentPerform(iterations: chunks) { ch in
                        var sum = 0.0, cnt = 0
                        // Positions in the other frames in fixed point (1/1024 px), exact at the ends of each 64-pixel
                        // run of a row and stepped linearly between them (the error is far below a pixel).
                        var fx = [Int](repeating: 0, count: 4), fy = fx, dfx = fx, dfy = fx
                        let wl = w - 2, hl = h - 2
                        @inline(__always) func bil(_ a: UnsafePointer<UInt8>, _ X: Int, _ Y: Int) -> Int {
                            let xi = X >> 10, yi = Y >> 10
                            if xi < 0 || yi < 0 || xi > wl || yi > hl { return -1 }
                            let ax = X & 1023, ay = Y & 1023, i = yi * w + xi
                            let top = Int(a[i]) * (1024 - ax) + Int(a[i + 1]) * ax
                            let bot = Int(a[i + w]) * (1024 - ax) + Int(a[i + w + 1]) * ax
                            return (top * (1024 - ay) + bot * ay) >> 10      // value x 1024
                        }
                        let ya = 1 + ch * rows / chunks, yb = 1 + (ch + 1) * rows / chunks
                        for y in ya..<yb {
                            let yd = Double(y)
                            var x0 = 1
                            while x0 < w - 1 {
                                let x1 = min(x0 + 64, w - 1), n = Double(x1 - x0)
                                for k in 0..<4 {
                                    let G = gp + 9 * k
                                    func mp(_ xd: Double) -> (Double, Double) { let iw = 1 / (G[6] * xd + G[7] * yd + G[8]); return ((G[0] * xd + G[1] * yd + G[2]) * iw, (G[3] * xd + G[4] * yd + G[5]) * iw) }
                                    let a = mp(Double(x0)), b = mp(Double(x1))
                                    fx[k] = Int((a.0 * 1024).rounded()); fy[k] = Int((a.1 * 1024).rounded())
                                    dfx[k] = Int(((b.0 - a.0) / n * 1024).rounded()); dfy[k] = Int(((b.1 - a.1) / n * 1024).rounded())
                                }
                                var X0 = fx[0], Y0 = fy[0], X1 = fx[1], Y1 = fy[1], X2 = fx[2], Y2 = fy[2], X3 = fx[3], Y3 = fy[3]
                                let dX0 = dfx[0], dY0 = dfy[0], dX1 = dfx[1], dY1 = dfy[1], dX2 = dfx[2], dY2 = dfy[2], dX3 = dfx[3], dY3 = dfy[3]
                                for x in x0..<x1 {
                                    defer { X0 += dX0; Y0 += dY0; X1 += dX1; Y1 += dY1; X2 += dX2; Y2 += dY2; X3 += dX3; Y3 += dY3 }
                                    let i = y * w + x, m = Int(mb[i]) << 10
                                    // the two nearer frames first: if both match, this pixel is background
                                    let v1 = bil(p1, X1, Y1); if v1 < 0 { continue }
                                    let v2 = bil(p2, X2, Y2); if v2 < 0 { continue }
                                    var dv: Int
                                    if abs(m - v1) < 6144 && abs(m - v2) < 6144 { dv = m - (v1 + v2) / 2 }
                                    else {
                                        let v0 = bil(p0, X0, Y0); if v0 < 0 { continue }
                                        let v3 = bil(p3, X3, Y3); if v3 < 0 { continue }
                                        let lo = max(min(v0, v1), min(v2, v3)), hi = min(max(v0, v1), max(v2, v3))
                                        dv = m - (lo + hi) / 2
                                    }
                                    let dd = Double(dv) / 1024
                                    dbb[i] = Int16(max(-32000, min(32000, dd)))
                                    sum += abs(dd); cnt += 1
                                }
                                x0 = x1
                            }
                        }
                        sbb[ch] = sum; cbb[ch] = cnt
                    }
                    }
                } }
            }
        } } } } }
        let th = Int16(max(10, sums.reduce(0, +) / Double(max(1, cnts.reduce(0, +))) * 6 + 4))
        let tl = Date()
        var seen = [Bool](repeating: false, count: w * h)
        var q = [Int](); q.reserveCapacity(4096)
        var out: [Cand] = []
        let th6 = Int16(Double(th) * 0.6)
        for i in 0..<(w * h) where d[i] >= th && !seen[i] {
            q.removeAll(keepingCapacity: true); q.append(i); seen[i] = true
            var nn = 0, sx = 0.0, sy = 0.0, sw = 0.0, x0 = Int.max, x1 = -1, y0 = Int.max, y1 = -1, wh = 0.0, pk = 0.0
            while let j = q.popLast() {
                let x = j % w, y = j / w, wt = Double(d[j])
                nn += 1; sx += Double(x) * wt; sy += Double(y) * wt; sw += wt; wh += Double(M.hw[j]); if wt > pk { pk = wt }
                x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y)
                if nn > 4000 { continue }
                if x > 0 && !seen[j - 1] && d[j - 1] >= th6 { seen[j - 1] = true; q.append(j - 1) }
                if x < w - 1 && !seen[j + 1] && d[j + 1] >= th6 { seen[j + 1] = true; q.append(j + 1) }
                if y > 0 && !seen[j - w] && d[j - w] >= th6 { seen[j - w] = true; q.append(j - w) }
                if y < h - 1 && !seen[j + w] && d[j + w] >= th6 { seen[j + w] = true; q.append(j + w) }
            }
            let bw = x1 - x0 + 1, bh = y1 - y0 + 1
            if nn > 1500 || bw > 70 || bh > 70 { continue }
            if nn > 6 && Double(nn) / Double(bw * bh) < 0.3 { continue }
            if Double(max(bw, bh)) > 4.5 * Double(min(bw, bh)) + 2 { continue }
            let xi = sx / sw, yi = sy / sw, r = M3.ap(M.A, xi, yi)
            out.append(Cand(f: c, xi: xi, yi: yi, x: r.0, y: r.1, n: nn, pk: pk, white: wh / Double(nn)))
        }
        tm[4] += Date().timeIntervalSince(tl)
        out.sort { $0.pk * Double($0.n).squareRoot() > $1.pk * Double($1.n).squareRoot() }
        if out.count > 40 { out = Array(out.prefix(40)) }
        if debug { for o in out { print("C", c, String(format: "%.1f %.1f %d %.0f", 2 * o.xi + 0.5, 2 * o.yi + 0.5, o.n, o.pk)) } }
        if debug && c % 30 == 0 { print("frame", c, "th", th, "cands", out.count, "chains", chains.count, "A", M.A.map { String(format: "%.3f", $0) }) }
        link(c, out)
        // Size only the blobs that are part of a track (the background frames for a frame stay in memory for one
        // more frame, so a track's first point is sized when its second one arrives).
        for ch in chains where !ch.closed && ch.p.count >= 2 && ch.p.last!.f == c {
            for q in ch.p.suffix(2) where !q.measured {
                guard let Mq = frame(q.f) else { continue }
                let oq = offs.compactMap { near(q.f + $0) }
                if oq.count < 4 { continue }
                measure(q, Mq, oq, oq.map { M3.mul(M3.inv($0.A), Mq.A) })
            }
        }
    }

    /// The light the ball adds over the background, on the full-resolution frame, kept pixel by pixel for sizing.
    private func measure(_ o: Cand, _ M: Frame, _ others: [Frame], _ Gs: [[Double]]) {
        let cx = 2 * o.xi + 0.5, cy = 2 * o.yi + 0.5, r0 = (Double(o.n) / Double.pi).squareRoot() * 2
        let R = max(4, r0 * 1.4 + 3), Rr = R + 2.5
        let GF = Gs.map { M3.mul(S, M3.mul($0, Si)) }
        var fl = 0.0, na = 0, ring = 0.0, nr = 0, ringB = 0.0
        var core: [Double] = [], pix: [Double] = []
        let xa = max(1, Int((cx - Rr).rounded(.down))), xb = min(W - 2, Int((cx + Rr).rounded(.up)))
        let ya = max(1, Int((cy - Rr).rounded(.down))), yb = min(H - 2, Int((cy + Rr).rounded(.up)))
        if xb < xa || yb < ya { return }
        for y in ya...yb { for x in xa...xb {
            let r = hypot(Double(x) - cx, Double(y) - cy); if r > Rr { continue }
            var v = [0.0, 0, 0, 0], ok = true
            for kk in 0..<4 {
                let G = GF[kk], xd = Double(x), yd = Double(y), iw = 1 / (G[6] * xd + G[7] * yd + G[8])
                let X = (G[0] * xd + G[1] * yd + G[2]) * iw, Y = (G[3] * xd + G[4] * yd + G[5]) * iw
                if !(X >= 0 && Y >= 0 && X < Double(W - 1) && Y < Double(H - 1)) { ok = false; break }
                let x0 = Int(X), y0 = Int(Y), fx = X - Double(x0), fy = Y - Double(y0), i = y0 * W + x0, a = others[kk].g
                v[kk] = (Double(a[i]) * (1 - fx) + Double(a[i + 1]) * fx) * (1 - fy) + (Double(a[i + W]) * (1 - fx) + Double(a[i + W + 1]) * fx) * fy
            }
            if !ok { continue }
            let lo = max(min(v[0], v[1]), min(v[2], v[3])), hi = min(max(v[0], v[1]), max(v[2], v[3])), bg = (lo + hi) / 2
            let val = Double(M.g[y * W + x]), dv = val - bg
            if r <= R { fl += dv; na += 1; core.append(val); pix.append(Double(x)); pix.append(Double(y)); pix.append(dv) }
            else { ring += dv; ringB += bg; nr += 1 }
        } }
        let ringM = nr > 0 ? ring / Double(nr) : 0
        o.flux = max(0.5, fl - ringM * Double(na)); o.bgL = nr > 0 ? ringB / Double(nr) : 0
        core.sort(by: >); let kk = max(1, Int((Double(core.count) * 0.04).rounded()))
        o.core = core.isEmpty ? 0 : core.prefix(kk).reduce(0, +) / Double(min(kk, core.count))
        var pp = [Float](repeating: 0, count: pix.count)
        var i = 0
        while i < pix.count { pp[i] = Float(pix[i] - cx); pp[i + 1] = Float(pix[i + 1] - cy); pp[i + 2] = Float(pix[i + 2] - ringM); i += 3 }
        o.pix = pp; o.measured = true
    }

    // MARK: tracks

    private func link(_ c: Int, _ cs: [Cand]) {
        var used = Set<Int>()
        let act = chains.filter { !$0.closed && c - $0.p.last!.f <= 4 }
        var pairs: [(ch: Chain, k: Int, dd: Double)] = []
        for ch in act {
            let L = ch.p.last!, gap = Double(c - L.f)
            var px = L.x, py = L.y, tol = 30 * gap
            if ch.p.count >= 2 {
                let Q = ch.p[max(0, ch.p.count - 3)], dt = Double(L.f - Q.f), vx = (L.x - Q.x) / dt, vy = (L.y - Q.y) / dt
                px = L.x + vx * gap; py = L.y + vy * gap; tol = 1.5 + 0.35 * hypot(vx, vy) * gap + 0.3 * Double(L.n).squareRoot()
            }
            for (k, o) in cs.enumerated() { let dd = hypot(o.x - px, o.y - py); if dd < tol { pairs.append((ch, k, dd / tol)) } }
        }
        pairs.sort { $0.dd < $1.dd }
        var took = Set<ObjectIdentifier>()
        for p in pairs where !took.contains(ObjectIdentifier(p.ch)) && !used.contains(p.k) {
            took.insert(ObjectIdentifier(p.ch)); used.insert(p.k); p.ch.p.append(cs[p.k])
        }
        for ch in chains where !ch.closed && c - ch.p.last!.f > 4 { ch.closed = true }
        for (k, o) in cs.enumerated() where !used.contains(k) { chains.append(Chain(o)) }
        if chains.count > 600 { chains = chains.filter { $0.p.count > 2 || c - $0.p.last!.f <= 4 } }
    }

    private var minLen: Int { max(8, Int((0.04 * fps).rounded())) }

    private final class Grp { var p: [Cand]; var dead = false; init(_ p: [Cand]) { self.p = p } }

    /// The pitch: a long, smooth, white track. Tracks broken for a few frames are joined on copies, so the live
    /// tracks keep growing untouched until the pitch is read.
    private func best() -> (p: [Cand], rms: Double)? {
        let joinWin = Int((0.05 * fps).rounded()) + 2
        let long = chains.filter { $0.p.count >= 5 }.sorted { $0.p[0].f < $1.p[0].f }.map { Grp($0.p) }
        var changed = true
        while changed {
            changed = false
            for A in long where !A.dead {
                let pa = Array(A.p.suffix(14)), t0 = pa[0].f, T = pa.map { Double($0.f - t0) }
                let deg = pa.count >= 6 ? 2 : 1
                let fx = Lin.polyfit(T, pa.map { $0.x }, deg), fy = Lin.polyfit(T, pa.map { $0.y }, deg), fa = A.p.last!.f
                let st = hypot(pa.last!.x - pa[0].x, pa.last!.y - pa[0].y) / Double(max(1, fa - t0))
                var bestB: (Grp, Double)? = nil
                // B may also overlap A's end (two tracks on the same ball for a few frames): use B's part after A
                for B in long where B !== A && !B.dead && B.p[0].f > A.p[0].f {
                    guard let q = B.p.first(where: { $0.f > fa }) else { continue }
                    let fb = q.f; if fb > fa + joinWin || B.p[0].f < fa - 12 { continue }
                    let dd = hypot(Lin.polyval(fx, Double(fb - t0)) - q.x, Lin.polyval(fy, Double(fb - t0)) - q.y)
                    let tol = 3 + 0.3 * st * Double(fb - fa)
                    if dd < tol && (bestB == nil || dd < bestB!.1) { bestB = (B, dd) }
                }
                if let (B, _) = bestB { A.p += B.p.filter { $0.f > fa }; B.dead = true; changed = true }
            }
        }
        var best: (p: [Cand], rms: Double, sc: Double)? = nil
        for ch in long where !ch.dead && ch.p.count >= minLen {
            let p = ch.p, t0 = p[0].f
            var rs = 0.0
            var s0 = 0
            while s0 < p.count {
                let seg = Array(p[s0..<min(p.count, s0 + 20)]); s0 += 20
                if seg.count < 5 { continue }
                let T = seg.map { Double($0.f - t0) }, fx = Lin.polyfit(T, seg.map { $0.x }, 2), fy = Lin.polyfit(T, seg.map { $0.y }, 2)
                for (i, q) in seg.enumerated() { rs += pow(Lin.polyval(fx, T[i]) - q.x, 2) + pow(Lin.polyval(fy, T[i]) - q.y, 2) }
            }
            let rms = (rs / Double(p.count)).squareRoot()
            let disp = hypot(p.last!.x - p[0].x, p.last!.y - p[0].y)
            let fl = p.map { $0.flux }.sorted(), grow = (max(fl.last!, 1) / max(fl[0], 1)).squareRoot()
            if disp < 8 && grow < 1.5 { continue }
            if rms > 1.5 + 0.02 * disp { continue }
            let wh = p.reduce(0) { $0 + $1.white } / Double(p.count)
            let sc = Double(p.count) * (0.3 + wh / 255) / (1 + rms)
            if best == nil || sc > best!.sc { best = (p, rms, sc) }
        }
        return best.map { ($0.p, $0.rms) }
    }

    /// After a track ends (and nothing could still join it), read it, report it, and start fresh.
    private func check(_ c: Int) {
        let joinWin = Int((0.05 * fps).rounded()) + 2
        for ch in chains { let L = ch.p.last!.f; if ch.p.count >= minLen && c - L > 4 && !ch.sched { ch.sched = true; evalAt = max(evalAt, L + joinWin + 6) } }
        if evalAt > 0 && c >= evalAt {
            if let bb = best(), c - bb.p.last!.f <= 4 + joinWin { evalAt = c + 5; return }
            evalAt = 0
            let r = result()
            if debug { let bb = chains.filter { $0.p.count >= minLen }.map { "\($0.p.count):\($0.p[0].f)-\($0.p.last!.f)" }; print("eval at", c, "chains", bb, "result", r.map { String(format: "%.1f span %.1f", $0.velo, $0.span) } ?? "nil") }
            chains = chains.filter { c - $0.p.last!.f <= 4 && $0.p.count < minLen }
            if let r = r, r.velo > 35, r.velo < 115, r.span > 20, Double(r.points) >= 0.08 * fps, r.firstFrame > lastEnd {
                lastEnd = r.lastFrame; count += 1; onPitch?(r)
            }
        }
        // Every couple of seconds with nothing in flight, make the current view the reference, so a phone that
        // slowly turns over minutes never drifts far from it.
        if c % Int((2 * fps).rounded()) == 0 && !chains.contains(where: { $0.p.count >= 3 }), let M = frame(c) {
            let R = M3.inv(M.A)
            for fr in ring where fr.f >= 0 { fr.A = M3.mul(R, fr.A) }
            for (key, a) in As { As[key] = M3.mul(R, a) }
            chains = []
        }
    }

    // MARK: reading a track

    private func findWhite(_ f: Int, _ px: Double, _ py: Double, _ rad: Double, _ thr: Double) -> (x: Double, y: Double, dd: Double)? {
        guard let idx = keepF.lastIndex(of: f), let A = As[f] else { return nil }
        let hw = keepW[idx], p = M3.ap(M3.inv(A), px, py), x = p.0, y = p.1
        let x0 = max(0, Int((x - rad).rounded(.down))), x1 = min(w - 1, Int((x + rad).rounded(.up)))
        let y0 = max(0, Int((y - rad).rounded(.down))), y1 = min(h - 1, Int((y + rad).rounded(.up)))
        if x1 <= x0 || y1 <= y0 { return nil }
        let ww = x1 - x0 + 1
        var seen = [Bool](repeating: false, count: ww * (y1 - y0 + 1))
        var best: (dd: Double, cx: Double, cy: Double)? = nil
        let t = UInt8(max(0, min(255, thr)))
        for yy in y0...y1 { for xx in x0...x1 {
            let li = (yy - y0) * ww + xx - x0
            if seen[li] || hw[yy * w + xx] < t { continue }
            var st = [li]; seen[li] = true
            var nn = 0, sx = 0.0, sy = 0.0
            while let j = st.popLast() {
                let jx = j % ww + x0, jy = j / ww + y0
                nn += 1; sx += Double(jx); sy += Double(jy)
                for (nx, ny) in [(jx - 1, jy), (jx + 1, jy), (jx, jy - 1), (jx, jy + 1)] {
                    if nx < x0 || ny < y0 || nx > x1 || ny > y1 { continue }
                    let nj = (ny - y0) * ww + nx - x0
                    if seen[nj] || hw[ny * w + nx] < t { continue }
                    seen[nj] = true; st.append(nj)
                }
            }
            if Double(nn) > maxBallArea { continue }
            let cx = sx / Double(nn), cy = sy / Double(nn), dd = hypot(cx - x, cy - y)
            if best == nil || dd < best!.dd { best = (dd, cx, cy) }
        } }
        guard let b = best else { return nil }
        let r = M3.ap(A, b.cx, b.cy)
        return (r.0, r.1, b.dd)
    }

    /// Ball diameter (full-res px) for each point. Across the line of travel, the light summed along the line has a
    /// peak of (contrast x diameter) and a total of (contrast x area): diameter = 4 total / (pi peak), whatever the blur.
    private func sizes(_ p: [Cand]) -> [Double] {
        var conts: [(i: Int, c: Double)] = []
        for (i, q) in p.enumerated() {
            if q.pix.isEmpty { continue }
            let a = p[max(0, i - 2)], c = p[min(p.count - 1, i + 2)]
            let dx = c.x - a.x, dy = c.y - a.y, l = hypot(dx, dy)
            let ux = l > 0.5 ? dx / l : 1, uy = l > 0.5 ? dy / l : 0, nx = Float(-uy), ny = Float(ux)
            let R = Int((Double(q.pix.count / 3) / Double.pi).squareRoot().rounded(.up)) + 2
            var prof = [Double](repeating: 0, count: 2 * R + 3)
            var j = 0
            while j < q.pix.count {
                let u = Double(q.pix[j] * nx + q.pix[j + 1] * ny) + Double(R + 1), b0 = Int(u.rounded(.down)), fr = u - Double(b0)
                if b0 >= 0 && b0 + 1 < prof.count { prof[b0] += Double(q.pix[j + 2]) * (1 - fr); prof[b0 + 1] += Double(q.pix[j + 2]) * fr }
                j += 3
            }
            var bi = 1
            for jj in 1..<(prof.count - 1) where prof[jj] > prof[bi] { bi = jj }
            let a0 = prof[bi - 1], bb = prof[bi], c0 = prof[bi + 1], den = a0 - 2 * bb + c0
            let pk = den < 0 ? bb - (a0 - c0) * (a0 - c0) / (8 * den) : bb
            let tot = prof.reduce(0, +)
            if pk <= 0 || tot <= 0 { continue }
            let d = 4 * tot / (Double.pi * pk)
            q.dProf = d
            if d > 2 { conts.append((i, pk / d)) }
        }
        let all = conts.map { $0.c }
        return p.enumerated().map { (i, q) in
            let near = conts.filter { abs($0.i - i) <= 15 }.map { $0.c }
            let con = near.count >= 4 ? Lin.median(near) : (!all.isEmpty ? Lin.median(all) : max(6, q.core - q.bgL))
            return 2 * (q.flux / max(4, con) / Double.pi).squareRoot()
        }
    }

    private struct P3 { var t: Double; var f: Int; var z: Double; var P: [Double]; var n: [Double]; var out = false }

    private func to3d(_ p: [Cand], _ dias: [Double]) -> [P3] {
        let cx = Double(W) / 2, cy = Double(H) / 2, t0 = p[0].f
        return p.enumerated().map { (i, q) in
            let X = 2 * q.x + 0.5, Y = 2 * q.y + 0.5, xn = (X - cx) / F, yn = -(Y - cy) / F, z = F * Radar3D.ballFt / dias[i]
            return P3(t: Double(q.f - t0) / fps, f: q.f, z: z, P: [xn * z, yn * z, z], n: Radar3D.norm([xn, yn, 1]))
        }
    }

    private func fitPts(_ pts: inout [P3]) -> Radar3D.Fit {
        var fit = Radar3D.fit(pts.map { ($0.t, $0.z, $0.P, $0.n) }, k: k, F: F)
        for _ in 0..<2 {
            let res = pts.map { q -> Double in let e = Radar3D.sub(fit.at(q.t, k), q.P); return abs(Radar3D.dot(e, q.n)) / q.z }
            let sg = Lin.median(res) * 1.4826 + 1e-4
            for i in pts.indices { pts[i].out = res[i] > 3.5 * sg }
            fit = Radar3D.fit(pts.filter { !$0.out }.map { ($0.t, $0.z, $0.P, $0.n) }, k: k, F: F)
        }
        return fit
    }

    private func project(_ fit: Radar3D.Fit, _ t: Double) -> (x: Double, y: Double, dia: Double) {
        let P = fit.at(t, k)
        return ((Double(W) / 2 + F * P[0] / P[2] - 0.5) / 2, (Double(H) / 2 - F * P[1] / P[2] - 0.5) / 2, F * Radar3D.ballFt / P[2])
    }

    private func result() -> RadarMetrics? {
        guard let b = best() else { return nil }
        var p = b.p
        // 1. The end: a ball that suddenly slows (in the glove) is the catch, not flight.
        var steps: [Double] = []
        for i in 1..<p.count { steps.append(hypot(p[i].x - p[i - 1].x, p[i].y - p[i - 1].y) / Double(p[i].f - p[i - 1].f)) }
        var rest: Cand? = nil
        if p.count > 9 {
            for i in max(8, p.count / 2)..<p.count {
                let ref = Lin.median(Array(steps[(i - 8)..<(i - 1)]))
                if ref > 1.2 && steps[i - 1] < 0.65 * ref && p.count - i >= 2 && steps[(i - 1)...].allSatisfy({ $0 < 0.65 * ref }) {
                    rest = p[i]; p = Array(p[0..<i]); break
                }
            }
        }
        // 2. Sizes and the 3D path (from the points that were sized).
        p = p.filter { $0.measured }
        if p.count < minLen { return nil }
        var dias = sizes(p)
        // The end, again, in 3D: after the catch the ball (in the glove, or whatever the track picked up next) leaves
        // the flight path. Fit the first part and cut where two points in a row are off it.
        if rest == nil && p.count >= 20 {
            let n0 = max(minLen, Int(Double(p.count) * 0.6))
            var head = to3d(Array(p[0..<n0]), Array(dias[0..<n0]))
            let fh = fitPts(&head), t0 = p[0].f
            var bad = 0
            for i in n0..<p.count {
                let pr = project(fh, Double(p[i].f - t0) / fps)
                let off = hypot(pr.x - p[i].x, pr.y - p[i].y), tol = 1.5 + 0.12 * pr.dia + 0.03 * Double(i - n0)
                let sizeOff = abs(dias[i] / pr.dia - 1)
                if off > tol || sizeOff > 0.4 { bad += 1 } else { bad = 0 }
                if bad == 2 { rest = p[i - 1]; p = Array(p[0..<(i - 1)]); dias = Array(dias[0..<(i - 1)]); break }
            }
        }
        var pts = to3d(p, dias)
        if debug { print("track", b.p.count, "measured", p.count, p.enumerated().filter { $0.offset % 6 == 0 }.map { "\($0.element.f):" + String(format: "%.1f/%.1f", dias[$0.offset], $0.element.dProf) }.joined(separator: " ")) }
        let fit = fitPts(&pts)
        let wh = Lin.median(p.prefix(12).map { $0.white })
        maxBallArea = max(12, 3 * Lin.median(p.map { Double($0.n) }))
        let t0f = p[0].f
        // 3. The release: follow the white ball back toward the hand while it stays on the fitted path.
        var S0 = p[0].f
        let Sstart = S0
        if Sstart - 1 >= Sstart - 12 {
            for f in stride(from: Sstart - 1, through: Sstart - 12, by: -1) {
                let pr = project(fit, Double(f - t0f) / fps), pn = project(fit, Double(f + 1 - t0f) / fps), st = hypot(pr.x - pn.x, pr.y - pn.y)
                guard let r = findWhite(f, pr.x, pr.y, 2.5 + 0.4 * st + 0.3 * pr.dia, max(60, wh * 0.7)),
                      r.dd <= 1.0 + 0.25 * pr.dia + 0.1 * st * Double(S0 - f) else { break }
                S0 = f
            }
        }
        // 4. The catch.
        var E = p.last!.f, tCatchF = Double(E) + 0.5
        if let rs = rest {
            let L = p.last!, st = hypot(L.x - rs.x, L.y - rs.y), ref = Lin.median(Array(steps.suffix(8)))
            tCatchF = Double(L.f) + min(1, st / max(0.5, ref))
        } else {
            for f in (E + 1)...(E + 5) {
                let pr = project(fit, Double(f - t0f) / fps), pn = project(fit, Double(f - 1 - t0f) / fps), st = hypot(pr.x - pn.x, pr.y - pn.y)
                guard let r = findWhite(f, pr.x, pr.y, 2 + 0.3 * st + 0.3 * pr.dia, max(60, wh * 0.7)), r.dd <= 1.0 + 0.25 * pr.dia + 0.15 * st else { break }
                E = f; tCatchF = Double(f) + 0.5
            }
        }
        let tRel = (Double(S0) - 0.5 - Double(t0f)) / fps, tCatch = (tCatchF - Double(t0f)) / fps
        let v0 = Radar3D.len(fit.V)
        let vRel = v0 / (1 + k * v0 * tRel)
        let P0 = fit.at(tRel, k), P1 = fit.at(tCatch, k)
        let span = Radar3D.len(Radar3D.sub(P1, P0))
        // the catch counts as seen if the ball stopped, or it was lost well inside the picture (not off the edge)
        let L = p.last!, lx = 2 * L.xi, ly = 2 * L.yi, margin = 3 * (dias.last ?? 6)
        let inside = lx > margin && ly > margin && lx < Double(W) - margin && ly < Double(H) - margin
        let catchSeen = rest != nil || inside
        var ext: Double? = nil
        if catchSeen { let e = 61.5 - span; if e > 3 && e < 9.5 { ext = e } }
        let path = stride(from: tRel, through: tCatch, by: 1 / fps).map { t -> (x: Double, y: Double) in let q = project(fit, t); return (2 * q.x + 0.5, 2 * q.y + 0.5) }
        return RadarMetrics(velo: vRel / 1.4666667, span: span, points: pts.count, ext: ext, catchSeen: catchSeen,
                            firstFrame: S0, lastFrame: E, path: path)
    }
}

// MARK: - small maths

enum M3 {
    static func mul(_ A: [Double], _ B: [Double]) -> [Double] {
        var C = [Double](repeating: 0, count: 9)
        for i in 0..<3 { for j in 0..<3 { C[i * 3 + j] = A[i * 3] * B[j] + A[i * 3 + 1] * B[3 + j] + A[i * 3 + 2] * B[6 + j] } }
        return C
    }
    static func inv(_ m: [Double]) -> [Double] {
        let a = m[0], b = m[1], c = m[2], d = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8]
        let A = e * i - f * h, B = -(d * i - f * g), C = d * h - e * g, det = a * A + b * B + c * C
        return [A / det, -(b * i - c * h) / det, (b * f - c * e) / det, B / det, (a * i - c * g) / det, -(a * f - c * d) / det, C / det, -(a * h - b * g) / det, (a * e - b * d) / det]
    }
    static func ap(_ A: [Double], _ x: Double, _ y: Double) -> (Double, Double) {
        let w = A[6] * x + A[7] * y + A[8]
        return ((A[0] * x + A[1] * y + A[2]) / w, (A[3] * x + A[4] * y + A[5]) / w)
    }
    static func rot(_ w: [Double]) -> [Double] {
        let t = (w[0] * w[0] + w[1] * w[1] + w[2] * w[2]).squareRoot()
        if t < 1e-12 { return [1, 0, 0, 0, 1, 0, 0, 0, 1] }
        let k = [w[0] / t, w[1] / t, w[2] / t], c = cos(t), s = sin(t), v = 1 - c
        return [c + k[0] * k[0] * v, k[0] * k[1] * v - k[2] * s, k[0] * k[2] * v + k[1] * s,
                k[1] * k[0] * v + k[2] * s, c + k[1] * k[1] * v, k[1] * k[2] * v - k[0] * s,
                k[2] * k[0] * v - k[1] * s, k[2] * k[1] * v + k[0] * s, c + k[2] * k[2] * v]
    }
}

enum Lin {
    static func solve(_ M: [[Double]], _ v: [Double]) -> [Double]? {
        let n = v.count
        var A = M.enumerated().map { $0.element + [v[$0.offset]] }
        for i in 0..<n {
            var p = i
            for r in (i + 1)..<max(i + 1, n) where abs(A[r][i]) > abs(A[p][i]) { p = r }
            A.swapAt(i, p)
            if abs(A[i][i]) < 1e-12 { return nil }
            for r in 0..<n where r != i {
                let f = A[r][i] / A[i][i]
                if f == 0 { continue }
                for c in i...n { A[r][c] -= f * A[i][c] }
            }
        }
        return (0..<n).map { A[$0][n] / A[$0][$0] }
    }
    static func polyfit(_ T: [Double], _ Y: [Double], _ deg: Int) -> [Double] {
        let n = deg + 1
        var M = [[Double]](repeating: [Double](repeating: 0, count: n), count: n), v = [Double](repeating: 0, count: n)
        for (i, t) in T.enumerated() {
            var pw = [Double](repeating: 1, count: n)
            for kk in 1..<max(1, n) { pw[kk] = pw[kk - 1] * t }
            for a in 0..<n { v[a] += pw[a] * Y[i]; for b in 0..<n { M[a][b] += pw[a] * pw[b] } }
        }
        return solve(M, v) ?? [Double](repeating: 0, count: n)
    }
    static func polyval(_ c: [Double], _ t: Double) -> Double { var s = 0.0; for kk in stride(from: c.count - 1, through: 0, by: -1) { s = s * t + c[kk] }; return s }
    static func median(_ a: [Double]) -> Double {
        if a.isEmpty { return 0 }
        let s = a.sorted(), m = s.count / 2
        return s.count % 2 == 1 ? s[m] : (s[m - 1] + s[m]) / 2
    }
}

enum Radar3D {
    static let ballFt = 2.9 / 12
    struct Fit {
        var P0: [Double], V: [Double], A: [Double], v: Double
        func at(_ t: Double, _ k: Double) -> [Double] {
            let s = Radar3D.tau(t, v, k)
            return (0..<3).map { P0[$0] + V[$0] * s + 0.5 * A[$0] * t * t }
        }
    }
    static func tau(_ t: Double, _ v: Double, _ k: Double) -> Double { v > 0 ? log(1 + k * v * t) / (k * v) : t }
    static func len(_ a: [Double]) -> Double { (a[0] * a[0] + a[1] * a[1] + a[2] * a[2]).squareRoot() }
    static func norm(_ a: [Double]) -> [Double] { let l = len(a); return a.map { $0 / l } }
    static func dot(_ a: [Double], _ b: [Double]) -> Double { a[0] * b[0] + a[1] * b[1] + a[2] * b[2] }
    static func sub(_ a: [Double], _ b: [Double]) -> [Double] { [a[0] - b[0], a[1] - b[1], a[2] - b[2]] }

    /// Weighted fit of P(t) = P0 + V tau(t) + A t^2/2. A point's error is large along its ray (depth from size)
    /// and small across it. The curve term may not act along the line of travel (drag is already in tau).
    static func fit(_ pts: [(t: Double, z: Double, P: [Double], n: [Double])], k: Double, F: Double) -> Fit {
        var v = 0.0
        var last: Fit? = nil
        for it in 0..<4 {
            var M = [[Double]](repeating: [Double](repeating: 0, count: 9), count: 9), b = [Double](repeating: 0, count: 9)
            for q in pts {
                let s = tau(q.t, v, k), c = [1, s, 0.5 * q.t * q.t], n = q.n
                let sz = max(0.05, q.z * 0.06), sp = max(0.01, q.z / F)
                var Wm = [[Double]](repeating: [0, 0, 0], count: 3)
                for i in 0..<3 { for j in 0..<3 { Wm[i][j] = n[i] * n[j] / (sz * sz) + ((i == j ? 1 : 0) - n[i] * n[j]) / (sp * sp) } }
                for a in 0..<3 { for i in 0..<3 {
                    let ra = a * 3 + i
                    for bb in 0..<3 { for j in 0..<3 { M[ra][bb * 3 + j] += c[a] * c[bb] * Wm[i][j] } }
                    for j in 0..<3 { b[ra] += c[a] * Wm[i][j] * q.P[j] }
                } }
            }
            for i in 0..<3 { M[6 + i][6 + i] += 1e-3 }
            if let L = last { let u = norm(L.V); for i in 0..<3 { for j in 0..<3 { M[6 + i][6 + j] += 1e4 * u[i] * u[j] } } }
            guard let s = Lin.solve(M, b) else { break }
            let V = Array(s[3..<6])
            var f = Fit(P0: Array(s[0..<3]), V: V, A: Array(s[6..<9]), v: v)
            v = len(V); f.v = v
            if it == 3 { return f }
            last = f
        }
        return last ?? Fit(P0: [0, 0, 1], V: [0, 0, 0], A: [0, 0, 0], v: 0)
    }
}
