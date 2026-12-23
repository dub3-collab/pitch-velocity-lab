// ContentView.swift
// Landscape screen: live camera on the left with the calibration and the last pitch drawn on it,
// numbers and controls on the right.

import SwiftUI
import AVFoundation
import UIKit

@main
struct PitchLabApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

struct ContentView: View {
    @StateObject private var camera = CameraController()
    @StateObject private var store = Store()
    @State private var calibStep = 0           // 0 off, 1 placing rubber, 2 placing plate
    @State private var dragPoint: Pt? = nil     // point being placed, buffer pixels
    @State private var tempRubber: Pt? = nil
    @State private var tempPts: [Pt] = []      // behind view: corners placed so far
    @State private var lastPath: [Pt] = []
    @State private var markError = false
    @State private var last: LoggedPitch? = nil
    @State private var lastTrack: [Pt] = []
    @State private var lastCatch: Pt? = nil
    @State private var showLog = false
    @State private var showSettings = false
    @State private var flash = false
    @State private var finding = false
    @State private var hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue

    private let gold = Color(red: 0.79, green: 0.64, blue: 0.36)

    var body: some View {
        HStack(spacing: 0) {
            cameraArea
            // On small phones (SE, mini) the panel can be taller than the screen: let it scroll there.
            ViewThatFits(in: .vertical) {
                panel
                ScrollView { panel }
            }
                .frame(width: 300)
                .background(Color(white: 0.07))
        }
        .ignoresSafeArea(edges: .vertical)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            camera.onPitch = handlePitch
            camera.onBehindPitch = handleBehindPitch
            camera.onRadarPitch = handleRadarPitch
            camera.setRadar(store.isRadar)
            camera.setBehindSettings(avgExtension: store.settings.avgExtension, moundInches: store.settings.moundInches)
            camera.setDrag(store.settings.dragPct)
            camera.start()
            if store.isBehind { camera.setBehindCalibration(store.behindCalibration) }
            else if let c = store.calibration { camera.setCalibration(c) }
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            let s = ProcessInfo.processInfo.thermalState
            DispatchQueue.main.async { hot = s == .serious || s == .critical }
        }
        .onChange(of: camera.bufferSize) { _, size in
            // A saved calibration only fits images of the size it was made on.
            if let c = store.calibration, (Int(size.width) != c.width || Int(size.height) != c.height) {
                store.calibration = nil
                camera.setCalibration(nil)
            }
            if let b = store.behindCalibration, (Int(size.width) != b.width || Int(size.height) != b.height) {
                store.behindCalibration = nil
                camera.setBehindCalibration(nil)
            }
            if store.calibration == nil { autoFindIfWanted() }
        }
        .onChange(of: store.setup) { _, _ in
            store.calibration = nil
            camera.setCalibration(nil)
            // the behind-the-mound marks are kept, since that camera spot is usually reused
            camera.setBehindCalibration(store.isBehind ? store.behindCalibration : nil)
            camera.setRadar(store.isRadar)
            last = nil; lastTrack = []; lastCatch = nil; lastPath = []; tempPts = []; calibStep = 0
            autoFindIfWanted()
        }
        .onChange(of: store.settings) { _, s in camera.setBehindSettings(avgExtension: s.avgExtension, moundInches: s.moundInches) }
        .onChange(of: store.distance) { _, d in
            if var c = store.calibration, !c.bullpen {
                c.distance = d
                store.calibration = c
                camera.setCalibration(c)
            }
        }
        .onChange(of: store.settings.dragPct) { _, v in camera.setDrag(v) }
        .onChange(of: store.fastShutter) { _, v in camera.applyFastShutter(v) }
        .sheet(isPresented: $showLog) { LogView(store: store) }
        .sheet(isPresented: $showSettings) { SettingsView(store: store, camera: camera) }
    }

    // MARK: camera + overlay

    private var cameraArea: some View {
        GeometryReader { geo in
            let map = Mapper(view: geo.size, buffer: camera.bufferSize)
            ZStack {
                CameraPreview(session: camera.session)
                Canvas { ctx, _ in drawOverlay(ctx, map) }
                    .allowsHitTesting(false)
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(placeGesture(map))
                    .allowsHitTesting(calibStep > 0)
                VStack {
                    statusBar
                    Spacer()
                    if calibStep > 0 { calibHint }
                }
                .padding(10)
                if store.isRadar { radarGun }
                if flash {
                    Rectangle().stroke(gold, lineWidth: 8).transition(.opacity)
                }
            }
        }
        .background(Color.black)
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle().fill(camera.running ? Color.green : Color.red).frame(width: 10, height: 10)
            Text(statusText).font(.system(size: 15, weight: .semibold))
            if hot {
                // A hot phone throttles the camera and drops frames, which makes readings rougher.
                Text("Phone is hot").font(.system(size: 13, weight: .semibold)).foregroundStyle(Color.orange)
            }
            Spacer()
            Text(camera.measuredFps > 0 ? "\(Int(camera.measuredFps.rounded())) fps" : camera.formatText)
                .font(.system(size: 13, weight: .medium).monospacedDigit())
                .foregroundStyle(camera.measuredFps > 0 && camera.measuredFps < camera.fps * 0.85 ? Color.orange : Color.white.opacity(0.8))
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.black.opacity(0.55), in: Capsule())
    }

    /// Radar mode: the last reading, big, like a radar gun, until the next pitch.
    private var radarGun: some View {
        VStack(spacing: 0) {
            if let p = last, p.metrics.radar == true {
                Text(String(format: "%.1f", p.metrics.velo))
                    .font(.system(size: 120, weight: .heavy).monospacedDigit()).foregroundStyle(gold)
                    .shadow(color: .black.opacity(0.7), radius: 6)
                Text(p.metrics.extensionFt.map { String(format: "mph · %.1f ft extension", $0) } ?? "mph")
                    .font(.system(size: 20, weight: .semibold)).foregroundStyle(.white).shadow(color: .black, radius: 4)
            } else {
                Text("– –").font(.system(size: 120, weight: .heavy)).foregroundStyle(gold.opacity(0.35))
            }
        }
        .allowsHitTesting(false)
    }

    private var statusText: String {
        if !camera.authorized { return "Camera access is off. Turn it on in Settings, PitchLab." }
        if store.isRadar { return "Radar · keep the whole throw in view" }
        if finding { return "Looking for the rubber and plate…" }
        if store.isBehind && calibStep > 0 {
            return ["Drag to one front corner of the rubber", "Drag to the other front corner of the rubber",
                    "Drag to one front corner of home plate (the edge facing the mound)", "Drag to the other front corner of home plate"][min(calibStep, 4) - 1]
        }
        if store.isBehind {
            if store.behindCalibration == nil { return markError ? "Those marks didn't work. The plate should look narrower or wider than the rubber. Tap Set up to try again." : "Tap Set up and mark the rubber and plate corners" }
            return "Watching for a pitch · run and ride"
        }
        if calibStep == 1 { return store.isBullpen ? "Drag to the front edge of the rubber" : "Drag to where the thrower plants their front foot" }
        if calibStep == 2 { return store.isBullpen ? "Drag to the back point of home plate" : "Drag to the target: partner's feet, net or wall" }
        if store.calibration == nil { return store.isBullpen ? "Tap Find or Tap to set the rubber and plate" : "Tap Set up to mark the thrower and the target" }
        return store.isBullpen ? "Watching for a pitch" : String(format: "Watching for a throw · %.0f ft", store.distance)
    }

    private var calibHint: some View {
        HStack {
            Text("Touch and drag. The crosshair sits above your finger. Lift to set it.")
                .font(.system(size: 14))
            Button("Cancel") { calibStep = 0; dragPoint = nil; tempRubber = nil; tempPts = [] }
                .buttonStyle(.bordered)
        }
        .padding(10)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
    }

    private func placeGesture(_ map: Mapper) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { v in
                let p = CGPoint(x: v.location.x, y: v.location.y - 70)   // keep the point visible above the finger
                dragPoint = map.toBuffer(p)
            }
            .onEnded { _ in
                guard let p = dragPoint else { return }
                if store.isBehind {
                    tempPts.append(p)
                    if tempPts.count >= 4 {
                        let b = BehindCalibration(rubber: Array(tempPts[0..<2]), plate: Array(tempPts[2..<4]),
                                                  width: Int(camera.bufferSize.width), height: Int(camera.bufferSize.height))
                        if b.isValid { store.behindCalibration = b; camera.setBehindCalibration(b); markError = false } else { markError = true }
                        tempPts = []; calibStep = 0
                    } else { calibStep = tempPts.count + 1 }
                    dragPoint = nil
                    return
                }
                if calibStep == 1 {
                    tempRubber = p
                    calibStep = 2
                } else if calibStep == 2, let r = tempRubber {
                    let c = Calibration(rubber: r, plate: p, width: Int(camera.bufferSize.width), height: Int(camera.bufferSize.height),
                                        distance: store.isBullpen ? PITCH_DISTANCE : store.distance, bullpen: store.isBullpen)
                    if c.isValid {
                        store.calibration = c
                        camera.setCalibration(c)
                    }
                    calibStep = 0
                    tempRubber = nil
                }
                dragPoint = nil
            }
    }

    private func drawOverlay(_ ctx: GraphicsContext, _ map: Mapper) {
        let goldC = gold
        func dot(_ p: Pt, _ c: Color, _ r: CGFloat = 6) {
            let q = map.toView(p)
            ctx.fill(Path(ellipseIn: CGRect(x: q.x - r, y: q.y - r, width: r * 2, height: r * 2)), with: .color(c))
        }
        func cross(_ p: Pt) {
            let q = map.toView(p)
            var path = Path()
            path.move(to: CGPoint(x: q.x - 18, y: q.y)); path.addLine(to: CGPoint(x: q.x - 4, y: q.y))
            path.move(to: CGPoint(x: q.x + 4, y: q.y)); path.addLine(to: CGPoint(x: q.x + 18, y: q.y))
            path.move(to: CGPoint(x: q.x, y: q.y - 18)); path.addLine(to: CGPoint(x: q.x, y: q.y - 4))
            path.move(to: CGPoint(x: q.x, y: q.y + 4)); path.addLine(to: CGPoint(x: q.x, y: q.y + 18))
            ctx.stroke(path, with: .color(.red), lineWidth: 2)
        }
        if store.isRadar { return }   // radar mode draws no lines
        let cal: Calibration? = calibStep == 0 ? store.calibration : nil
        if let c = cal {
            var line = Path()
            line.move(to: map.toView(c.rubber)); line.addLine(to: map.toView(c.plate))
            ctx.stroke(line, with: .color(goldC), lineWidth: 2)
            for s in stride(from: 10.0, to: 60.0, by: 10.0) {
                var t = Path()
                t.move(to: map.toView(c.toPx(s: s, h: 0))); t.addLine(to: map.toView(c.toPx(s: s, h: 1.2)))
                ctx.stroke(t, with: .color(goldC), lineWidth: 2)
                ctx.draw(Text("\(Int(s))'").font(.system(size: 11, weight: .semibold)).foregroundColor(goldC),
                         at: map.toView(c.toPx(s: s, h: 2)))
            }
            dot(c.rubber, goldC); dot(c.plate, goldC)
        }
        if let r = tempRubber { dot(r, goldC) }
        for p in tempPts { dot(p, goldC, 4) }
        if store.isBehind, calibStep == 0, let b = store.behindCalibration {
            for pair in [b.rubber, b.plate] where pair.count == 2 {
                var l = Path(); l.move(to: map.toView(pair[0])); l.addLine(to: map.toView(pair[1]))
                ctx.stroke(l, with: .color(goldC), lineWidth: 2)
                dot(pair[0], goldC, 4); dot(pair[1], goldC, 4)
            }
            if let g = b.geo {
                var l = Path(); l.move(to: map.toView(g.mr)); l.addLine(to: map.toView(g.mp))
                ctx.stroke(l, with: .color(goldC.opacity(0.6)), style: StrokeStyle(lineWidth: 1.5, dash: [6, 6]))
            }
            if lastPath.count > 1 {
                var l = Path(); l.move(to: map.toView(lastPath[0])); for q in lastPath.dropFirst() { l.addLine(to: map.toView(q)) }
                ctx.stroke(l, with: .color(Color(red: 1, green: 0.35, blue: 0.21)), lineWidth: 3)
            }
        }
        if let p = dragPoint { cross(p) }
        if calibStep == 0 {
            for (i, p) in lastTrack.enumerated() { dot(p, i == 0 ? .white : Color(red: 1, green: 0.35, blue: 0.21), i == 0 ? 6 : 3) }
            if let c = lastCatch {
                let q = map.toView(c)
                ctx.stroke(Path(CGRect(x: q.x - 14, y: q.y - 14, width: 28, height: 28)), with: .color(.green), lineWidth: 2)
            }
        }
    }

    // MARK: side panel

    private var panel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let p = last {
                resultCard(p)
            } else if store.isRadar {
                VStack(alignment: .leading, spacing: 6) {
                    Text("PitchLab").font(.system(size: 30, weight: .heavy)).foregroundStyle(gold)
                    Text("Radar: hold the phone up from anywhere (behind the catcher, the side, at an angle) with the whole throw in view, from the hand to the glove. Nothing to mark. The speed pops up after each catch.")
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("PitchLab").font(.system(size: 30, weight: .heavy)).foregroundStyle(gold)
                    Text("Put the phone on a tripod beside the mound-to-plate line, far enough back to see the rubber and the plate. Calibrate once, then just pitch. Numbers appear after each catch.")
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Picker("Setup", selection: $store.setup) {
                Text("Radar").tag("radar")
                Text("Bullpen").tag("bullpen")
                Text("Catch").tag("catch")
                Text("Net/wall").tag("net")
                Text("Behind").tag("behind")
            }
            .pickerStyle(.segmented)
            if store.isBehind {
                Picker("Throws", selection: $store.throwsHand) {
                    Text("Right-handed").tag("R")
                    Text("Left-handed").tag("L")
                }
                .pickerStyle(.segmented)
            }
            if !store.isBullpen && !store.isBehind && !store.isRadar {
                Stepper(String(format: "Distance %.0f ft", store.distance), value: $store.distance, in: 15...200, step: 5)
                    .font(.system(size: 15))
            }
            TextField(store.isBullpen ? "Pitcher" : "Thrower", text: $store.pitcher)
                .textFieldStyle(.roundedBorder)
            Picker("Pitch type", selection: $store.pitchType) {
                Text("Pitch type: none").tag("")
                ForEach(pitchTypes, id: \.self) { Text("Pitch type: " + $0).tag($0) }
            }
            .pickerStyle(.menu)
            HStack {
                if store.isBullpen {
                    Button { findMarks() } label: { Label("Find", systemImage: "wand.and.stars") }
                        .buttonStyle(.borderedProminent).tint(gold).foregroundStyle(.black)
                        .disabled(finding)
                }
                if !store.isRadar {
                    Button { calibStep = 1; dragPoint = nil; tempPts = [] } label: { Label(store.isBullpen ? "Tap" : "Set up", systemImage: "scope") }
                        .buttonStyle(.bordered)
                    Button { clearFrame() } label: { Image(systemName: "eraser") }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Clear frame")
                }
                Button { showLog = true } label: { Label("Log \(store.log.count)", systemImage: "list.bullet") }
                    .buttonStyle(.bordered)
                Button { showSettings = true } label: { Image(systemName: "gearshape") }
                    .buttonStyle(.bordered)
            }
        }
        .padding(14)
    }

    private func resultCard(_ p: LoggedPitch) -> some View {
        let m = p.metrics
        return VStack(alignment: .leading, spacing: 8) {
            Text("Pitch \(store.log.firstIndex(where: { $0.id == p.id }).map { $0 + 1 } ?? store.log.count)\(p.pitcher.isEmpty ? "" : " · " + p.pitcher)")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(String(format: "%.1f", m.velo)).font(.system(size: 64, weight: .heavy).monospacedDigit()).foregroundStyle(gold)
                Text("mph").font(.system(size: 18, weight: .semibold)).foregroundStyle(gold)
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                if m.radar == true {
                    row("Extension", m.extensionFt.map { String(format: "%.1f ft (est.)", $0) } ?? "glove not seen")
                    row("Perceived", m.perceived.map { String(format: "%.1f mph (est.)", $0) } ?? "–")
                    row("Flight seen", m.seenFt.map { String(format: "%.0f ft", $0) } ?? "–")
                } else if let run = m.run {
                    row("Run", String(format: "%.1f in %@ side", abs(run), run >= 0 ? "arm" : "glove"))
                    row("Ride", m.ivb.map { String(format: "%.1f in", $0) } ?? "–")
                    row("Release side", m.releaseSide.map { String(format: "%.1f ft %@", abs($0), $0 >= 0 ? "arm side" : "glove side") } ?? "–")
                    row("Crossed plate", (m.plateHeight.map { feetInches($0) } ?? "–") + (m.plateSide.map { String(format: " high, %.0f in %@", abs($0 * 12), $0 >= 0 ? "arm" : "glove") } ?? ""))
                    row("Approach angle", m.vaa.map { String(format: "%.1f°", $0) } ?? "–")
                } else if m.bullpen {
                    row("Perceived", m.perceived.map { String(format: "%.1f mph", $0) } ?? "needs 120+ fps")
                    row("Extension", m.extensionFt.map { String(format: "%.2f ft", $0) } ?? "needs 120+ fps")
                    row("Vertical break", m.ivb.map { String(format: "%.1f in", $0) } ?? "–")
                    row("Approach angle", m.vaa.map { String(format: "%.1f°", $0) } ?? "–")
                } else {
                    row("Thrown", m.throwDistance.map { String(format: "%.0f ft", $0) } ?? "–")
                }
                if m.radar != true { row("Release height", m.releaseHeightFt.map { feetInches($0) } ?? "–") }
                row(m.bullpen ? "At the plate" : "At the target", String(format: "%.1f mph", m.plateVelo))
                row(m.bullpen ? "Time to plate" : "Flight time", String(format: "%.0f ms", (m.bullpen ? m.timeToPlate : (m.flightTime ?? m.timeToPlate)) * 1000))
                if m.run == nil && m.radar != true { row("Catch", m.gloveSeen ? (m.flightTime.map { String(format: "glove at %.0f ms", $0 * 1000) } ?? "seen") : "ball lost") }
            }
            .font(.system(size: 15))
            if m.run == nil && m.radar != true && (m.points < 15 || (m.extensionFt.map { $0 < 3 || $0 > 9 } ?? false)) {
                Text("Short track. Check the calibration and lighting.").font(.system(size: 13)).foregroundStyle(.orange)
            }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(k).foregroundStyle(.secondary)
            Text(v).fontWeight(.semibold).monospacedDigit()
        }
    }

    // MARK: finding the rubber and plate

    private func autoFindIfWanted() {
        if store.isBullpen && store.autoFind && store.calibration == nil && camera.bufferSize.width > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { findMarks() }
        }
    }

    /// Wipe the rubber and plate marks, the last track, release and catch marks, so the user can redo them or press Find.
    private func clearFrame() {
        store.calibration = nil
        camera.setCalibration(nil)
        if store.isBehind { store.behindCalibration = nil; camera.setBehindCalibration(nil) }
        last = nil; lastTrack = []; lastCatch = nil; lastPath = []
        calibStep = 0; dragPoint = nil; tempRubber = nil; tempPts = []
    }

    private func findMarks() {
        guard !finding else { return }
        finding = true
        camera.findRubberAndPlate { r in
            finding = false
            guard let r = r else {
                if store.calibration == nil { calibStep = 1 }   // fall back to dragging the points by hand
                return
            }
            let c = Calibration(rubber: r.rubber, plate: r.plate, width: Int(camera.bufferSize.width),
                                height: Int(camera.bufferSize.height))
            store.calibration = c
            camera.setCalibration(c)
        }
    }

    // MARK: pitch handling

    private func handleBehindPitch(_ r: BehindResult) {
        guard store.isBehind else { return }
        let arm: Double = store.throwsHand == "L" ? -1 : 1
        let m = PitchMetrics.fromBehind(r.metrics, arm: arm, settings: store.settings)
        let entry = LoggedPitch(pitcher: store.pitcher, metrics: m, type: store.pitchType.isEmpty ? nil : store.pitchType, throwsHand: store.throwsHand)
        store.log.append(entry)
        last = entry
        lastTrack = r.points.enumerated().filter { $0.offset % 3 == 0 }.map { Pt(x: $0.element.x, y: $0.element.y) }
        lastPath = r.path
        lastCatch = nil
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        withAnimation(.easeOut(duration: 0.2)) { flash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { withAnimation { flash = false } }
        if store.announce {
            let u = AVSpeechUtterance(string: String(format: "%.1f. Run %.0f. Ride %.0f.", m.velo, abs(m.run ?? 0), m.ivb ?? 0))
            u.rate = 0.55
            Speaker.shared.speak(u)
        }
    }


    private func handleRadarPitch(_ r: RadarMetrics) {
        guard store.isRadar else { return }
        let m = PitchMetrics.fromRadar(r, settings: store.settings)
        let entry = LoggedPitch(pitcher: store.pitcher, metrics: m, type: store.pitchType.isEmpty ? nil : store.pitchType)
        store.log.append(entry)
        last = entry
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        if store.announce {
            let u = AVSpeechUtterance(string: String(format: "%.1f", m.velo))
            u.rate = 0.55
            Speaker.shared.speak(u)
        }
    }

    private func handlePitch(_ track: PitchTrack, _ cal: Calibration) {
        guard let m = PitchMetrics.compute(track: track, calib: cal, settings: store.settings) else { return }
        let entry = LoggedPitch(pitcher: store.pitcher, metrics: m, type: store.pitchType.isEmpty ? nil : store.pitchType)
        store.log.append(entry)
        last = entry
        lastTrack = (track.flight.first.map { [Pt(x: $0.x, y: $0.y)] } ?? []) +
            track.flight.dropFirst().enumerated().filter { $0.offset % 3 == 0 }.map { Pt(x: $0.element.x, y: $0.element.y) }
        lastCatch = track.catchInfo?.point
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        withAnimation(.easeOut(duration: 0.2)) { flash = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { withAnimation { flash = false } }
        if store.announce {
            let u = AVSpeechUtterance(string: String(format: "%.1f", m.velo))
            u.rate = 0.55
            Speaker.shared.speak(u)
        }
    }
}

enum Speaker { static let shared = AVSpeechSynthesizer() }

func feetInches(_ ft: Double) -> String {
    let t = Int((ft * 12).rounded())
    return "\(t / 12)' \(t % 12)\""
}

/// Maps between camera-buffer pixels and points in the preview (aspect fit, same orientation).
struct Mapper {
    let view: CGSize
    let buffer: CGSize
    private var scale: CGFloat {
        guard buffer.width > 0, buffer.height > 0 else { return 1 }
        return min(view.width / buffer.width, view.height / buffer.height)
    }
    private var offset: CGPoint {
        CGPoint(x: (view.width - buffer.width * scale) / 2, y: (view.height - buffer.height * scale) / 2)
    }
    func toView(_ p: Pt) -> CGPoint { CGPoint(x: offset.x + CGFloat(p.x) * scale, y: offset.y + CGFloat(p.y) * scale) }
    func toBuffer(_ p: CGPoint) -> Pt { Pt(x: Double((p.x - offset.x) / scale), y: Double((p.y - offset.y) / scale)) }
}
