import CoreGraphics
import Foundation
import Observation
import UIKit

enum FlashMode: String, CaseIterable {
    case auto, on, off

    var next: FlashMode {
        switch self {
        case .auto: .on
        case .on: .off
        case .off: .auto
        }
    }
}

enum DateStampMode: String, CaseIterable {
    case off, date, dateTime
}

/// What the viewfinder shows while no photo is on its way.
enum SessionState {
    case starting
    case live
    /// Access is missing; the message says what to allow in Settings.
    case denied(String)
    case unavailable(String)
}

/// A photo on its way. It covers the live picture until its review ends.
enum ShotState {
    case capturing
    case review(UIImage)
    case failed(String)
}

/// Settings the capture queues read; copied under a lock because they change on the main thread.
struct CaptureSettings {
    var camera = Camera.all[0]
    var zoom: Float = 0
    var flash: FlashMode = .auto
    var dateStamp: DateStampMode = .date
    var clockOffsetSeconds: Double = 0
    var facebookCopy = false
    /// The shutter takes movies, and the viewfinder shows their picture.
    var movies = false

    var cameraClockDate: Date { Date().addingTimeInterval(clockOffsetSeconds) }
}

@MainActor
@Observable
final class CameraModel {
    private static let defaults = UserDefaults.standard

    var camera: Camera {
        didSet {
            Self.defaults.set(Int(camera.rawValue), forKey: "camera")
            if camera != oldValue { zoom = 0 }
            publishSettings()
            if takesMovies { takesMovies = camera.hasMovies }
        }
    }
    /// The shutter starts and stops a movie instead of taking photos.
    var takesMovies = false {
        didSet {
            publishSettings()
            capture.prepareForMovies()
        }
    }
    /// When the running movie began.
    private(set) var movieStart: Date?
    /// Without the microphone movies have no sound.
    var hasMicrophone = true
    var zoom: Float = 0 {
        didSet {
            lightZoomBar()
            publishSettings()
        }
    }
    var flash: FlashMode = .auto { didSet { publishSettings() } }
    /// Off for a camera without a date stamp.
    var dateStamp: DateStampMode {
        get { dateStamps[camera.info.stamp] ?? .off }
        set {
            dateStamps[camera.info.stamp] = newValue
            Self.defaults.set(newValue.rawValue, forKey: Self.dateStampKeys[camera.info.stamp]!)
            publishSettings()
        }
    }
    /// The setting for each style of stamp. As on the cameras, Canon's starts on and Nikon's off.
    private var dateStamps: [UInt32: DateStampMode]
    private static let dateStampKeys: [UInt32: String] = [1: "dateStamp", 2: "dateStampNikon"]
    var clockOffsetSeconds: Double {
        didSet {
            Self.defaults.set(clockOffsetSeconds, forKey: "clockOffsetSeconds")
            publishSettings()
        }
    }
    var facebookCopy: Bool {
        didSet {
            Self.defaults.set(facebookCopy, forKey: "facebookCopy")
            publishSettings()
        }
    }
    var session: SessionState = .starting
    private(set) var shot: ShotState? {
        didSet { capture.update(covered: shot != nil) }
    }
    /// Grows with every saved photo; what shows the album or the free space refreshes on it.
    private(set) var photosSaved = 0
    /// False until the camera's first frame is on screen.
    var hasLivePicture = false
    /// The zoom bar lights up while zooming and dims 1.5 s later.
    private(set) var zoomBarLit = false
    /// The newest photo in the Overshoot album, shown on the gallery key.
    var lastThumbnail: UIImage?

    @ObservationIgnored let capture = CaptureService()
    @ObservationIgnored private var reviewEnd: Task<Void, Never>?
    @ObservationIgnored private var zoomBarDim: Task<Void, Never>?

    var cameraClockDate: Date { Date().addingTimeInterval(clockOffsetSeconds) }

    init() {
        let defaults = Self.defaults
        camera = Camera.all.first { Int($0.rawValue) == defaults.integer(forKey: "camera") } ?? Camera.all[0]
        clockOffsetSeconds = defaults.double(forKey: "clockOffsetSeconds")
        facebookCopy = defaults.bool(forKey: "facebookCopy")
        dateStamps = [1: .date, 2: .off]
        for (style, key) in Self.dateStampKeys {
            if let mode = DateStampMode(rawValue: defaults.string(forKey: key) ?? "") { dateStamps[style] = mode }
        }
        capture.model = self
        publishSettings()
        DispatchQueue.global(qos: .utility).async { CaptureDump.removeOldDumpsUnlessEnabled() }
    }

    private func lightZoomBar() {
        zoomBarLit = true
        zoomBarDim?.cancel()
        zoomBarDim = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { zoomBarLit = false }
        }
    }

    private func publishSettings() {
        capture.update(settings: CaptureSettings(
            camera: camera,
            zoom: zoom,
            flash: flash,
            dateStamp: dateStamp,
            clockOffsetSeconds: clockOffsetSeconds,
            facebookCopy: facebookCopy,
            movies: takesMovies && camera.hasMovies
        ))
    }

    var isCapturing: Bool { if case .capturing = shot { true } else { false } }

    /// Takes a photo, or starts or stops a movie. A review on screen gives way to it, as on a real
    /// compact.
    func shutter() {
        guard case .live = session, !isCapturing else { return }
        reviewEnd?.cancel()
        if takesMovies {
            shot = nil
            if movieStart == nil {
                movieStart = Date()
                capture.startMovie()
            } else {
                stopMovie()
            }
            return
        }
        shot = .capturing
        capture.capturePhoto()
    }

    /// Shows the finished photo, or what went wrong, for 2 s: the compacts' default review time.
    func finish(_ result: ShotState) {
        shot = result
        reviewEnd?.cancel()
        reviewEnd = Task {
            // iOS cancels a capture when the app is left, so a failure waits for someone to see it.
            if case .failed = result, UIApplication.shared.applicationState != .active {
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) { break }
            }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { shot = nil }
        }
    }

    func stopMovie() {
        guard movieStart != nil else { return }
        movieStart = nil
        capture.stopMovie()
    }

    func movieSaved() {
        photosSaved += 1
        Task { await loadLastThumbnail() }
    }

    func dismissReview() {
        guard !isCapturing else { return }
        reviewEnd?.cancel()
        shot = nil
    }

    func photoSaved(_ image: UIImage) {
        photosSaved += 1
        let scale = 160 / max(image.size.width, image.size.height)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        Task { lastThumbnail = await image.byPreparingThumbnail(ofSize: size) }
    }

    /// Reads the newest album photo without prompting for access.
    func loadLastThumbnail() async {
        guard PhotoLibrary.isAuthorized, let newest = PhotoLibrary.newest() else {
            lastThumbnail = nil
            return
        }
        lastThumbnail = await PhotoLibrary.image(for: newest, size: CGSize(width: 160, height: 160), mode: .aspectFill)
    }
}
