// CameraController.swift
// Runs the back camera at the highest frame rate the phone offers (240 fps on iPhone 8 and later)
// and hands every frame to the PitchDetector on a background queue.

import AVFoundation
import SwiftUI

final class CameraController: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()

    @Published var fps: Double = 0             // frame rate the camera is set to
    @Published var measuredFps: Double = 0     // frames actually arriving
    @Published var bufferSize: CGSize = .zero  // camera image size in pixels (landscape)
    @Published var authorized = true
    @Published var running = false
    @Published var zoom: CGFloat = 1
    @Published var maxZoom: CGFloat = 1
    @Published var formatText = ""

    /// Called on the main queue for every detected pitch.
    var onPitch: ((PitchTrack, Calibration) -> Void)?
    /// Called on the main queue for every pitch seen from behind the mound.
    var onBehindPitch: ((BehindResult) -> Void)?
    /// Called on the main queue for every pitch the hand-held radar reads.
    var onRadarPitch: ((RadarMetrics) -> Void)?

    private let output = AVCaptureVideoDataOutput()
    private let sessionQueue = DispatchQueue(label: "pitchlab.session")
    private let videoQueue = DispatchQueue(label: "pitchlab.video", qos: .userInteractive)
    private var device: AVCaptureDevice?
    private var detector: PitchDetector?
    private var pendingCalibration: Calibration?
    private var behind: BehindDetector?
    private var pendingBehind: BehindCalibration?
    private var behindSettings = (ext: 6.0, mound: 10.0)
    private var dragPct = 8.0
    private var radar: RadarDetector?
    private var radarOn = false
    private var radarFps = 240.0
    private var fovDeg: Double = 0      // horizontal field of view of the format at 1x
    private var zoomFactor: Double = 1
    private var frameCount = 0
    private var frameWindowStart = CACurrentMediaTime()

    // MARK: setup

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndRun()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    self.authorized = ok
                    if ok { self.configureAndRun() }
                }
            }
        default:
            authorized = false
        }
    }

    func stop() {
        sessionQueue.async {
            if self.session.isRunning { self.session.stopRunning() }
            DispatchQueue.main.async { self.running = false }
        }
    }

    private func configureAndRun() {
        sessionQueue.async {
            if self.device == nil { self.configure() }
            if !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async { self.running = self.session.isRunning }
            // Let auto exposure settle, then switch to a fast shutter so the ball is sharp.
            self.sessionQueue.asyncAfter(deadline: .now() + 1.5) { self.applyFastShutter(true) }
        }
    }

    private func configure() {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .inputPriority

        guard let dev = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: dev),
              session.canAddInput(input) else { return }
        session.addInput(input)
        device = dev

        // Pick the fastest format; among equally fast ones prefer 1920x1080, then larger.
        var best: AVCaptureDevice.Format?
        var bestScore = -1.0
        for f in dev.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let maxRate = f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 0
            let w = Double(dims.width), h = Double(dims.height)
            if w > 1920 || h > 1080 { continue }
            let sub = CMFormatDescriptionGetMediaSubType(f.formatDescription)
            let fullRange = sub == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange ? 0.5 : 0
            let sizeScore = (w == 1920 && h == 1080) ? 2000.0 : w / 1000
            let score = min(maxRate, 240) * 10000 + sizeScore + fullRange
            if score > bestScore { bestScore = score; best = f }
        }

        if let f = best, (try? dev.lockForConfiguration()) != nil {
            dev.activeFormat = f
            let rate = min(240, f.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? 30)
            let dur = CMTime(value: 1, timescale: CMTimeScale(rate.rounded()))
            dev.activeVideoMinFrameDuration = dur
            dev.activeVideoMaxFrameDuration = dur
            let fov = Double(f.videoFieldOfView)
            videoQueue.async { self.fovDeg = fov; self.radarFps = rate.rounded(); self.radar = nil }
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            dev.unlockForConfiguration()
            let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let maxZ = min(f.videoMaxZoomFactor, 4)
            DispatchQueue.main.async {
                self.fps = rate.rounded()
                self.maxZoom = maxZ
                self.formatText = "\(dims.width)x\(dims.height) at \(Int(rate.rounded())) fps"
            }
            makeDetector(fps: rate.rounded())
        }

        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(output) { session.addOutput(output) }
        if let c = output.connection(with: .video), c.isVideoRotationAngleSupported(0) {
            c.videoRotationAngle = 0    // keep the sensor's native landscape orientation
        }
    }

    private func makeDetector(fps: Double) {
        videoQueue.async {
            let d = PitchDetector(fps: fps)
            d.dragPct = self.dragPct
            d.onPitch = { [weak self, weak d] track in
                guard let self = self, let cal = d?.calib else { return }
                DispatchQueue.main.async { self.onPitch?(track, cal) }
            }
            if let c = self.pendingCalibration { d.setCalibration(c) }
            self.detector = d
            let bd = BehindDetector(fps: fps)
            bd.dragPct = self.dragPct; bd.avgExtension = self.behindSettings.ext; bd.moundInches = self.behindSettings.mound
            bd.onPitch = { [weak self] r in DispatchQueue.main.async { self?.onBehindPitch?(r) } }
            bd.setCalibration(self.pendingBehind)
            self.behind = bd
        }
    }

    // MARK: controls

    func setCalibration(_ c: Calibration?) {
        videoQueue.async {
            self.pendingCalibration = c
            self.detector?.setCalibration(c)
        }
    }

    /// Behind-the-mound marks; nil turns that view off.
    func setBehindCalibration(_ c: BehindCalibration?) {
        videoQueue.async {
            self.pendingBehind = c
            self.behind?.setCalibration(c)
        }
    }

    func setBehindSettings(avgExtension: Double, moundInches: Double) {
        videoQueue.async {
            self.behindSettings = (avgExtension, moundInches)
            self.behind?.avgExtension = avgExtension
            if self.behind?.moundInches != moundInches { self.behind?.moundInches = moundInches; self.behind?.setCalibration(self.pendingBehind) }
        }
    }

    /// Radar mode: the hand-held, any-angle reader runs instead of the calibrated ones.
    func setRadar(_ on: Bool) {
        videoQueue.async {
            self.radarOn = on
            if !on { self.radar = nil }
        }
    }

    func setDrag(_ pct: Double) {
        videoQueue.async {
            self.radar?.dragPct = pct
            self.dragPct = pct
            self.detector?.dragPct = pct
            self.behind?.dragPct = pct
        }
    }

    func setZoom(_ z: CGFloat) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            let v = max(1, min(z, min(dev.activeFormat.videoMaxZoomFactor, 4)))
            dev.videoZoomFactor = v
            dev.unlockForConfiguration()
            self.videoQueue.async { self.zoomFactor = Double(v) }
            DispatchQueue.main.async { self.zoom = v }
        }
    }

    /// A short shutter (1/1000 s) keeps the ball round instead of a streak. ISO is raised to keep brightness.
    func applyFastShutter(_ on: Bool) {
        sessionQueue.async {
            guard let dev = self.device, (try? dev.lockForConfiguration()) != nil else { return }
            defer { dev.unlockForConfiguration() }
            if on, dev.isExposureModeSupported(.custom) {
                let f = dev.activeFormat
                var target = CMTime(value: 1, timescale: 1000)
                if CMTimeCompare(target, f.minExposureDuration) < 0 { target = f.minExposureDuration }
                if CMTimeCompare(target, f.maxExposureDuration) > 0 { target = f.maxExposureDuration }
                let cur = CMTimeGetSeconds(dev.exposureDuration)
                let ratio = cur > 0 ? cur / CMTimeGetSeconds(target) : 1
                let iso = min(max(dev.iso * Float(ratio), f.minISO), f.maxISO)
                dev.setExposureModeCustom(duration: target, iso: iso, completionHandler: nil)
            } else if dev.isExposureModeSupported(.continuousAutoExposure) {
                dev.exposureMode = .continuousAutoExposure
            }
        }
    }

    // MARK: frames

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let t = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        guard CVPixelBufferGetPlaneCount(pb) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) else { return }
        let w = CVPixelBufferGetWidthOfPlane(pb, 0), h = CVPixelBufferGetHeightOfPlane(pb, 0)
        let size = CGSize(width: w, height: h)
        if size != lastSize {
            lastSize = size
            DispatchQueue.main.async { self.bufferSize = size }
        }
        let view = FrameView(y: UnsafePointer(yBase.assumingMemoryBound(to: UInt8.self)),
                             yStride: CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
                             uv: UnsafePointer(uvBase.assumingMemoryBound(to: UInt8.self)),
                             uvStride: CVPixelBufferGetBytesPerRowOfPlane(pb, 1),
                             width: w, height: h)
        if radarOn {
            // focal length in pixels from the lens's field of view and the zoom
            if fovDeg > 0 {
                let F = Double(w) / 2 / tan(fovDeg * .pi / 360) * zoomFactor
                if radar == nil || radar!.W != w || radar!.H != h {
                    let r = RadarDetector(width: w, height: h, fps: radarFps, focal: F)
                    r.dragPct = dragPct
                    r.onPitch = { [weak self] m in DispatchQueue.main.async { self?.onRadarPitch?(m) } }
                    radar = r
                } else if abs(radar!.F - F) > 0.5 { radar!.setFocal(F) }
                radar?.process(view, time: t)
            }
        } else {
            detector?.process(view, time: t)
            behind?.process(view, time: t)
            feedMarks(view, time: t)
        }

        frameCount += 1
        let now = CACurrentMediaTime()
        if now - frameWindowStart >= 1 {
            let m = Double(frameCount) / (now - frameWindowStart)
            frameCount = 0
            frameWindowStart = now
            DispatchQueue.main.async { self.measuredFps = m }
        }
    }

    private var lastSize: CGSize = .zero

    // MARK: find the rubber and plate

    private var markFinder: MarkFinder?
    private var markNext = 0.0
    private var markDone: ((Pt, Pt)?) -> Void = { _ in }

    /// Looks at the scene for about two seconds and reports the rubber and plate, or nil.
    func findRubberAndPlate(_ done: @escaping ((rubber: Pt, plate: Pt)?) -> Void) {
        videoQueue.async {
            self.markFinder = nil
            self.markNext = 0
            self.markDone = { r in DispatchQueue.main.async { done(r.map { (rubber: $0.0, plate: $0.1) }) } }
            self.markWanted = true
        }
    }

    private var markWanted = false

    private func feedMarks(_ v: FrameView, time: Double) {
        guard markWanted, time >= markNext else { return }
        if markFinder == nil { markFinder = MarkFinder(width: v.width, height: v.height) }
        markFinder!.add(v)
        markNext = time + 0.25
        if markFinder!.count >= 8 {
            let r = markFinder!.find()
            markWanted = false
            markFinder = nil
            markDone(r.map { ($0.rubber, $0.plate) })
        }
    }
}

/// Camera preview. The app runs in landscape (home button / bottom edge on the right), which matches the
/// sensor's native orientation, so preview pixels map to buffer pixels with a plain scale and offset.
struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.backgroundColor = .black
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspect
        return v
    }

    func updateUIView(_ v: PreviewView, context: Context) {
        if let c = v.previewLayer.connection, c.isVideoRotationAngleSupported(0) {
            c.videoRotationAngle = 0
        }
    }
}
