import AVFoundation
import CoreGraphics
import OvershootCore
import UIKit
import os

/// Owns the capture session, runs the live preview through the core pipeline, and takes photos.
/// Session state belongs to `sessionQueue`; what other queues share is behind locks.
final class CaptureService: NSObject, @unchecked Sendable {
    weak var model: CameraModel?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "co.aidanpinard.overshoot.session")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private var device: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private let preview = PreviewPipeline()
    private let settingsLock = OSAllocatedUnfairLock(initialState: CaptureSettings())
    private let pausedLock = OSAllocatedUnfairLock(initialState: false)
    private var configured = false
    /// Whether the viewfinder is on screen.
    private var wanted = false
    private var frameCounter: UInt32 = 0
    /// The emulated camera's auto-flash decision for the latest preview frame. Auto flash follows
    /// it instead of the iPhone's own decision, which rarely fires in rooms a compact would light.
    private let flashNeeded = OSAllocatedUnfairLock(initialState: false)
    /// Photos the camera has not delivered yet, by the unique ID of their settings.
    private var shots: [Int64: Shot] = [:]

    private struct Shot {
        let settings: CaptureSettings
        let date: Date
        let orientation: Int
        let previewFocalLength35mm: Float
        let backgroundTime: BackgroundTime
    }

    func update(settings: CaptureSettings) {
        settingsLock.withLock { $0 = settings }
    }

    private var settings: CaptureSettings { settingsLock.withLock { $0 } }

    private var paused: Bool {
        get { pausedLock.withLock { $0 } }
        set { pausedLock.withLock { $0 = newValue } }
    }

    func start() {
        sessionQueue.async { [self] in wanted = true }
        Task {
            guard await authorize() else { return }
            sessionQueue.async { [self] in
                if !configured { configured = configure() }
                updateRunning()
            }
        }
    }

    func stop() {
        // Until the session runs again the shutter has nothing to take a photo with.
        publish(.starting)
        sessionQueue.async { [self] in
            wanted = false
            updateRunning()
        }
    }

    /// Runs the session while it is wanted, and until every photo taken is delivered.
    private func updateRunning() {
        guard configured else { return }
        if wanted {
            if !session.isRunning { session.startRunning() }
            publish(session.isRunning ? .live : .unavailable("The camera is not available right now"))
        } else if shots.isEmpty, session.isRunning {
            session.stopRunning()
        }
    }

    private func publish(_ state: SessionState) {
        DispatchQueue.main.async { [weak self] in self?.model?.session = state }
    }

    /// Asks for camera and Photos access on first use, before a photo depends on them. Returns
    /// false after publishing what is missing.
    private func authorize() async -> Bool {
        guard AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) != nil else {
            publish(.unavailable("No camera on this device."))
            return false
        }
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            publish(.denied("Allow camera access in Settings to use Overshoot."))
            return false
        }
        guard await PhotoLibrary.authorize() else {
            publish(.denied("Allow Photos access in Settings to save your photos."))
            return false
        }
        return true
    }

    /// Returns false after publishing the reason the camera cannot run.
    private func configure() -> Bool {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else { return false }
        session.beginConfiguration()
        session.sessionPreset = .photo
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            session.commitConfiguration()
            publish(.unavailable("Cannot open the camera"))
            return false
        }
        session.addInput(input)
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        // deliversPreviewSizedOutputBuffers throws unless automatic sizing is off first.
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = true
        videoOutput.setSampleBufferDelegate(self, queue: preview.queue)
        guard session.canAddOutput(videoOutput), session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            publish(.unavailable("Cannot configure the camera"))
            return false
        }
        session.addOutput(videoOutput)
        session.addOutput(photoOutput)
        if let connection = videoOutput.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            // Stabilization crops the field of view; the photo has none.
            if connection.isVideoStabilizationSupported { connection.preferredVideoStabilizationMode = .off }
        }
        session.commitConfiguration()
        self.device = device
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        configurePhotoOutput(device)
        observeSession()
        return true
    }

    /// Runs after commitConfiguration: the preset picks the active format at commit, and the
    /// photo output rejects dimensions that format does not support.
    private func configurePhotoOutput(_ device: AVCaptureDevice) {
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        let largest = supported.max { $0.width * $0.height < $1.width * $1.height }
        let capped = supported.first { $0.width == 4032 && $0.height == 3024 }
        if let dimensions = capped ?? largest { photoOutput.maxPhotoDimensions = dimensions }
        // Allocates the RAW buffers now instead of at the first photo.
        photoOutput.setPreparedPhotoSettingsArray([makePhotoSettings()]) { _, _ in }
    }

    private func observeSession() {
        let center = NotificationCenter.default
        center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
            let reason = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int).flatMap(AVCaptureSession.InterruptionReason.init)
            // Leaving the foreground is not worth a message: nobody sees it, and it would flash on return.
            if reason != .videoDeviceNotAvailableInBackground { self?.publish(.unavailable("The camera is not available right now")) }
        }
        center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.async { self?.updateRunning() }
        }
        center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            Logger.capture.error("session failed: \(error?.localizedDescription ?? "unknown")")
            if error?.code == .mediaServicesWereReset {
                self?.sessionQueue.async { self?.updateRunning() }
            } else {
                self?.publish(.unavailable("The camera stopped. Leave Overshoot and come back to try again."))
            }
        }
    }

    private func makePhotoSettings() -> AVCapturePhotoSettings {
        if let raw = photoOutput.availableRawPhotoPixelFormatTypes.first(where: AVCapturePhotoOutput.isBayerRAWPixelFormat) {
            return AVCapturePhotoSettings(rawPixelFormatType: raw)
        }
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        settings.photoQualityPrioritization = .speed
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        return settings
    }

    /// Equivalents compare diagonals: a 4:3 frame with the 43.27 mm diagonal of 35 mm film is
    /// 34.6 mm wide.
    private func focalLength35mm(_ device: AVCaptureDevice) -> Float {
        let halfAngle = Double(device.activeFormat.videoFieldOfView) / 2 * .pi / 180
        return Float(17.3 / tan(halfAngle))
    }

    @MainActor func capturePhoto() {
        let date = settings.cameraClockDate
        let backgroundTime = BackgroundTime()
        sessionQueue.async { [self] in
            // Without a live connection, as during an interruption, capturePhoto throws an exception.
            guard let device, session.isRunning, photoOutput.connection(with: .video)?.isActive == true else {
                finish(.failed("The camera is not available right now"))
                end(backgroundTime)
                return
            }
            paused = true
            let settings = self.settings
            let photoSettings = makePhotoSettings()
            let flash: AVCaptureDevice.FlashMode = switch settings.flash {
            case _ where !settings.camera.hasFlash: .off
            case .auto: flashNeeded.withLock { $0 } ? .on : .off
            case .on: .on
            case .off: .off
            }
            if photoOutput.supportedFlashModes.contains(flash) { photoSettings.flashMode = flash }
            let angle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90
            shots[photoSettings.uniqueID] = Shot(
                settings: settings,
                date: date,
                orientation: Self.exifOrientation(angle: angle),
                previewFocalLength35mm: focalLength35mm(device),
                backgroundTime: backgroundTime
            )
            photoOutput.capturePhoto(with: photoSettings, delegate: self)
        }
    }

    static func exifOrientation(angle: CGFloat) -> Int {
        switch Int(angle.rounded()) {
        case 90: 6
        case 180: 3
        case 270: 8
        default: 1
        }
    }

    /// Shows the result and lets the live picture run again.
    private func finish(_ result: ShotState) {
        paused = false
        DispatchQueue.main.async { [weak self] in self?.model?.finish(result) }
    }
}

extension CaptureService: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard !paused, let device, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        // The core asserts matching aspect ratios; skip frames that are not 3:4 portrait.
        let aspect = Double(width) / Double(height) / (Double(PreviewPipeline.width) / Double(PreviewPipeline.height))
        guard abs(aspect - 1) < 0.009 else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let settings = self.settings
        var source = overshoot_source_bgra8(
            pixels: base.assumingMemoryBound(to: UInt8.self),
            width: UInt32(width),
            height: UInt32(height),
            row_bytes: UInt32(CVPixelBufferGetBytesPerRow(pixelBuffer))
        )
        frameCounter &+= 1
        var frame = overshoot_frame(
            settings: settings,
            exposureTime: Float(device.exposureDuration.seconds),
            iso: device.iso,
            aperture: device.lensAperture,
            flashFired: false,
            focalLength35mm: focalLength35mm(device),
            temperature: temperature(device),
            seed: frameCounter
        )
        let result = preview.process(&source, &frame)
        flashNeeded.withLock { $0 = result.flash_needed != 0 }
        guard let image = RGBAImage.make(result.output_rgba, width: Int(result.output_width), height: Int(result.output_height)) else { return }
        CaptureDump.record(preview: image)
        DispatchQueue.main.async { [weak self] in self?.model?.previewImage = image }
    }

    /// The scene's white-balance temperature, or 0 when the gains are outside the range that
    /// `temperatureAndTintValues` accepts without an exception.
    private func temperature(_ device: AVCaptureDevice) -> Float {
        let gains = device.deviceWhiteBalanceGains
        let range = 1...max(1, device.maxWhiteBalanceGain)
        guard [gains.redGain, gains.greenGain, gains.blueGain].allSatisfy(range.contains) else { return 0 }
        return device.temperatureAndTintValues(for: gains).temperature
    }
}

extension CaptureService: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        // Without the photo, didFinishCaptureFor reports the failure.
        guard error == nil else { return }
        sessionQueue.async { [self] in
            guard let shot = shots.removeValue(forKey: photo.resolvedSettings.uniqueID) else { return }
            // The gallery may be open and waiting for this photo to rest the camera.
            if !wanted { updateRunning() }
            StillPipeline.queue.async { [self] in develop(photo, shot) }
        }
    }

    /// Always the last callback of a capture: a shot still waiting here has no photo.
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: Error?) {
        sessionQueue.async { [self] in
            guard let shot = shots.removeValue(forKey: resolvedSettings.uniqueID) else { return }
            Logger.capture.error("capture failed: \(error?.localizedDescription ?? "no photo")")
            if !wanted { updateRunning() }
            finish(.failed("The last photo was not taken"))
            end(shot.backgroundTime)
        }
    }

    /// Lets iOS suspend the app again, without the memory a photo finished in the background took.
    private func end(_ backgroundTime: BackgroundTime) {
        DispatchQueue.main.async {
            if UIApplication.shared.applicationState == .background { StillPipeline.release() }
            backgroundTime.end()
        }
    }

    /// Runs on `StillPipeline.queue`. The review starts before the photo is encoded and saved.
    private func develop(_ photo: AVCapturePhoto, _ shot: Shot) {
        defer { end(shot.backgroundTime) }
        do {
            let still = try StillRenderer.develop(
                photo: photo,
                settings: shot.settings,
                date: shot.date,
                orientation: shot.orientation,
                previewFocalLength35mm: shot.previewFocalLength35mm
            )
            let display = still.display
            finish(.review(display))
            try StillRenderer.save(still, settings: shot.settings, date: shot.date)
            DispatchQueue.main.async { [weak self] in self?.model?.photoSaved(display) }
        } catch {
            Logger.capture.error("photo failed: \(error)")
            finish(.failed((error as? StillError)?.rawValue ?? "Cannot save the photo"))
        }
    }
}

/// Lets a photo be finished and saved after the app leaves the foreground. iOS terminates an app that
/// keeps the time past its limit, so running out ends it too.
@MainActor
final class BackgroundTime {
    private var task = UIBackgroundTaskIdentifier.invalid

    init() {
        task = UIApplication.shared.beginBackgroundTask(withName: "Save photo") { [weak self] in self?.end() }
    }

    func end() {
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
        task = .invalid
    }
}

enum RGBAImage {
    /// Copies RGBA8 pixels into a new `CGImage`.
    static func make(_ pixels: UnsafePointer<UInt8>, width: Int, height: Int) -> CGImage? {
        guard let context = context(nil, width: width, height: height), let data = context.data else { return nil }
        data.copyMemory(from: pixels, byteCount: width * height * 4)
        return context.makeImage()
    }

    /// Draws into `pixels`, or into its own memory without them.
    static func context(_ pixels: UnsafeMutablePointer<UInt8>?, width: Int, height: Int) -> CGContext? {
        CGContext(
            data: pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )
    }
}

extension Logger {
    static let capture = Logger(subsystem: "co.aidanpinard.overshoot", category: "capture")
}
