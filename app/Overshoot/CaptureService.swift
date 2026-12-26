import AVFoundation
import CoreGraphics
import OvershootCore
import UIKit
import os

/// Owns the capture session, draws the live picture, and takes photos and movies.
/// Session state belongs to `sessionQueue`; what other queues share is behind locks.
final class CaptureService: NSObject, @unchecked Sendable {
    weak var model: CameraModel?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "co.aidanpinard.overshoot.session")
    private let videoOutput = AVCaptureVideoDataOutput()
    private let photoOutput = AVCapturePhotoOutput()
    private let soundOutput = AVCaptureAudioDataOutput()
    private var microphone: AVCaptureDeviceInput?
    private var device: AVCaptureDevice?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private let previewQueue = DispatchQueue(label: "co.aidanpinard.overshoot.preview")
    let livePicture = LivePicture()
    private let settingsLock = OSAllocatedUnfairLock(initialState: CaptureSettings())
    /// Whether a photo covers the live picture, which then only meters.
    private let coveredLock = OSAllocatedUnfairLock(initialState: false)
    private var configured = false
    /// Whether the viewfinder is on screen.
    private var wanted = false
    private var frameCounter: UInt32 = 0
    private var hasDrawn = false
    /// How the emulated camera would expose the latest preview frame. Auto flash follows it instead
    /// of the iPhone's own decision, which rarely fires in rooms a compact would light.
    private let exposure = OSAllocatedUnfairLock(initialState: overshoot_exposure())
    /// Belongs to `previewQueue`. A movie begins with the first frame after `startMovie`.
    private var movie: Movie?
    /// Photos the camera has not delivered yet, by the unique ID of their settings.
    private var shots: [Int64: Shot] = [:]

    private struct Shot {
        let settings: CaptureSettings
        let date: Date
        let orientation: Int
        let previewFocalLength35mm: Float
        let backgroundTime: BackgroundTime
    }

    private struct Movie {
        let camera: Camera
        let date: Date
        let rotation: CGFloat
        let hasSound: Bool
        var recorder: MovieRecorder?
    }

    func update(settings: CaptureSettings) {
        settingsLock.withLock { $0 = settings }
    }

    private var settings: CaptureSettings { settingsLock.withLock { $0 } }

    func update(covered: Bool) {
        coveredLock.withLock { $0 = covered }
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
        DispatchQueue.main.async { [weak self] in
            self?.model?.session = state
            // Nothing more comes from a camera that stopped.
            if case .live = state {} else { self?.model?.stopMovie() }
        }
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
        // The passes read sRGB; with a photo output the session would pick Display P3.
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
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
        videoOutput.setSampleBufferDelegate(self, queue: previewQueue)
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
        useOneToneCurve(device)
        configurePhotoOutput(device)
        observeSession()
        return true
    }

    /// The emulated cameras gave the whole picture one tone curve; the iPhone gives each part its own.
    /// Runs after every commitConfiguration: a new format resets it.
    private func useOneToneCurve(_ device: AVCaptureDevice) {
        if device.activeFormat.isGlobalToneMappingSupported, (try? device.lockForConfiguration()) != nil {
            device.isGlobalToneMappingEnabled = true
            device.unlockForConfiguration()
        }
        Logger.capture.notice("one tone curve: \(device.isGlobalToneMappingEnabled)")
    }

    /// Runs after commitConfiguration: the preset picks the active format at commit, and the
    /// photo output rejects dimensions that format does not support.
    private func configurePhotoOutput(_ device: AVCaptureDevice) {
        let supported = device.activeFormat.supportedMaxPhotoDimensions
        let largest = supported.max { $0.width * $0.height < $1.width * $1.height }
        let capped = supported.first { $0.width == 4032 && $0.height == 3024 }
        if let dimensions = capped ?? largest { photoOutput.maxPhotoDimensions = dimensions }
        // Allocates the RAW buffers now instead of at the first photo.
        let exposure = AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
            exposureDuration: device.activeFormat.minExposureDuration,
            iso: device.activeFormat.minISO
        )
        photoOutput.setPreparedPhotoSettingsArray([makePhotoSettings(), makePhotoSettings(exposure: exposure)]) { _, _ in }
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

    private func makePhotoSettings(exposure: AVCaptureManualExposureBracketedStillImageSettings? = nil) -> AVCapturePhotoSettings {
        if let raw = photoOutput.availableRawPhotoPixelFormatTypes.first(where: AVCapturePhotoOutput.isBayerRAWPixelFormat) {
            // A bracket of one sets a photo's exposure and leaves the viewfinder's alone. It also turns
            // the lens stabilization off, so the photo has the shake of the hand.
            if let exposure, photoOutput.maxBracketedCapturePhotoCount > 0 {
                return AVCapturePhotoBracketSettings(rawPixelFormatType: raw, processedFormat: nil, bracketedSettings: [exposure])
            }
            return AVCapturePhotoSettings(rawPixelFormatType: raw)
        }
        let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.hevc])
        settings.photoQualityPrioritization = .speed
        settings.maxPhotoDimensions = photoOutput.maxPhotoDimensions
        return settings
    }

    /// The iPhone's exposure moved to the emulated camera's shutter time, as far as the sensitivity
    /// reaches, so that what moves blurs as in that camera's photos. iOS throws an exception for a
    /// value outside the format's range.
    private func manualExposure(_ device: AVCaptureDevice, seconds: Double) -> AVCaptureManualExposureBracketedStillImageSettings? {
        let format = device.activeFormat
        let light = device.exposureDuration.seconds * Double(device.iso)
        guard light.isFinite, light > 0, seconds > 0 else { return nil }
        let reachable = min(max(seconds, light / Double(format.maxISO)), light / Double(format.minISO))
        let duration = CMTime(seconds: reachable, preferredTimescale: 1_000_000_000)
        return .manualExposureSettings(
            exposureDuration: min(max(duration, format.minExposureDuration), format.maxExposureDuration),
            iso: min(max(Float(light / reachable), format.minISO), format.maxISO)
        )
    }

    /// Takes the microphone and the camera's frame rate while the shutter takes movies, and gives both
    /// back afterwards: a session with a microphone stops the music that other apps play.
    func prepareForMovies() {
        Task {
            let allowed = if settings.movies { await AVCaptureDevice.requestAccess(for: .audio) } else { false }
            sessionQueue.async { [self] in
                let settings = settings
                setMicrophone(on: allowed && settings.movies)
                setFrameRate(settings.movies ? settings.camera.info.movie_frames_per_second : nil)
                if let device { useOneToneCurve(device) }
                let hasMicrophone = microphone != nil
                DispatchQueue.main.async { [weak self] in self?.model?.hasMicrophone = hasMicrophone }
            }
        }
    }

    private func setMicrophone(on: Bool) {
        guard on != (microphone != nil) else { return }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        if let microphone {
            session.removeOutput(soundOutput)
            session.removeInput(microphone)
            self.microphone = nil
        } else if let device = AVCaptureDevice.default(for: .audio), let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input), session.canAddOutput(soundOutput) {
            session.addInput(input)
            session.addOutput(soundOutput)
            soundOutput.setSampleBufferDelegate(self, queue: previewQueue)
            microphone = input
        }
    }

    /// Nil restores the format's own rate. iOS throws an exception for a rate that the format lacks.
    private func setFrameRate(_ rate: UInt32?) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        var duration = CMTime.invalid
        if let rate, ranges.contains(where: { $0.minFrameRate <= Double(rate) && Double(rate) <= $0.maxFrameRate }) {
            duration = CMTime(value: 1, timescale: CMTimeScale(rate))
        }
        // In this order the shortest duration never exceeds the longest.
        device.activeVideoMinFrameDuration = .invalid
        device.activeVideoMaxFrameDuration = duration
        device.activeVideoMinFrameDuration = duration
    }

    @MainActor func startMovie() {
        let settings = settings
        sessionQueue.async { [self] in
            // The frames are upright when the iPhone is.
            let angle = (rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? 90) - 90
            let hasSound = microphone != nil
            previewQueue.async { [self] in
                movie = Movie(camera: settings.camera, date: settings.cameraClockDate, rotation: angle * .pi / 180, hasSound: hasSound)
            }
        }
    }

    @MainActor func stopMovie() {
        let backgroundTime = BackgroundTime()
        // The same way as startMovie, so that a stop never overtakes its start.
        sessionQueue.async { [self] in
            previewQueue.async { [self] in
                let movie = movie
                self.movie = nil
                Task {
                    do {
                        guard let movie, let recorder = movie.recorder else { throw CocoaError(.fileWriteUnknown) }
                        let file = try await recorder.finish()
                        try PhotoLibrary.save(movie: file, date: movie.date)
                        await model?.movieSaved()
                    } catch {
                        Logger.capture.error("movie failed: \(error)")
                        finish(.failed("Cannot save the movie"))
                    }
                    await backgroundTime.end()
                }
            }
        }
    }

    /// The movie's recorder, made for the size of the first picture.
    private func recorder(for look: overshoot_look) -> MovieRecorder? {
        guard let movie else { return nil }
        if let recorder = movie.recorder { return recorder }
        let info = movie.camera.info
        do {
            let recorder = try MovieRecorder(.init(
                width: Int(look.geometry.output_width),
                height: Int(look.geometry.output_height),
                framesPerSecond: Int(info.movie_frames_per_second),
                soundRate: movie.hasSound ? Int(info.movie_sound_rate_hz) : nil,
                make: String(cString: info.make),
                model: String(cString: info.model),
                date: movie.date,
                rotation: movie.rotation
            ))
            self.movie?.recorder = recorder
            return recorder
        } catch {
            Logger.capture.error("cannot record: \(error)")
            self.movie = nil
            // Stopping reports it.
            DispatchQueue.main.async { [weak self] in self?.model?.stopMovie() }
            return nil
        }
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
            let settings = self.settings
            let exposure = self.exposure.withLock { $0 }
            let wantsFlash = settings.flash == .on || (settings.flash == .auto && exposure.flash_needed != 0)
            let fires = wantsFlash && settings.camera.hasFlash && photoOutput.supportedFlashModes.contains(.on)
            // iOS exposes for the flash itself.
            let photoSettings = makePhotoSettings(exposure: fires ? nil : manualExposure(device, seconds: Double(exposure.exposure_time_s)))
            if fires { photoSettings.flashMode = .on }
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

    private func finish(_ result: ShotState) {
        DispatchQueue.main.async { [weak self] in self?.model?.finish(result) }
    }
}

extension CaptureService: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === soundOutput {
            movie?.recorder?.append(sound: sampleBuffer)
            return
        }
        guard let device, let frame = CMSampleBufferGetImageBuffer(sampleBuffer),
              let (look, metered) = look(for: frame, from: device)
        else { return }
        exposure.withLock { $0 = metered }
        guard !coveredLock.withLock({ $0 }) else { return }
        let time = sampleBuffer.presentationTimeStamp
        if let recorder = recorder(for: look), let picture = recorder.buffer(at: time) {
            livePicture.draw(frame, look: look, into: picture) { recorder.append(picture, at: time) }
        } else {
            livePicture.draw(frame, look: look)
        }
        if !hasDrawn {
            hasDrawn = true
            DispatchQueue.main.async { [weak self] in self?.model?.hasLivePicture = true }
        }
    }

    /// Meters the frame. Nil for a frame that is not portrait, as before the rotation applies.
    private func look(for frame: CVPixelBuffer, from device: AVCaptureDevice) -> (overshoot_look, overshoot_exposure)? {
        let width = CVPixelBufferGetWidth(frame)
        let height = CVPixelBufferGetHeight(frame)
        guard width < height else { return nil }
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(frame) else { return nil }
        var source = overshoot_source_bgra8(
            pixels: base.assumingMemoryBound(to: UInt8.self),
            width: UInt32(width),
            height: UInt32(height),
            row_bytes: UInt32(CVPixelBufferGetBytesPerRow(frame))
        )
        frameCounter &+= 1
        let settings = settings
        var frame = overshoot_frame(
            settings: settings,
            exposureTime: Float(device.exposureDuration.seconds),
            iso: device.iso,
            aperture: device.lensAperture,
            flashFired: false,
            focalLength35mm: focalLength35mm(device),
            temperature: temperature(device),
            seed: frameCounter,
            movie: settings.movies
        )
        var look = overshoot_look()
        let exposure = overshoot_preview_look(&source, &frame, LivePicture.widthMax, LivePicture.heightMax, &look)
        return (look, exposure)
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
