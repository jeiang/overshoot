import Foundation
import OvershootCore

/// An emulated camera: an index into the Zig profiles, which hold every fact about it.
struct Camera: Hashable {
    let rawValue: UInt32

    static let all = (0..<overshoot_camera_count()).map(Camera.init)

    var info: overshoot_camera_info { overshoot_camera_info_get(rawValue) }
    var hasDateStamp: Bool { info.has_date_stamp != 0 }
    var hasFlash: Bool { info.has_flash != 0 }
    var zoomRatio: Float { info.zoom_ratio }
    var name: String { String(cString: info.name) }
    var badge: String { String(cString: info.badge) }
    var cliName: String { String(cString: info.cli_name) }

    var next: Camera { Self.all[(Int(rawValue) + 1) % Self.all.count] }

    /// The magnification the lens really reaches: most zooms rest only at fixed positions.
    func zoomRatio(at zoom: Float) -> Float { overshoot_camera_zoom_ratio(rawValue, zoom) }
}

extension overshoot_frame {
    /// The core asserts its input, so exposure the device reports as missing, zero or not finite
    /// is passed as unknown; the core then keeps a neutral exposure.
    init(
        settings: CaptureSettings,
        exposureTime: Float?,
        iso: Float?,
        aperture: Float?,
        flashFired: Bool,
        focalLength35mm: Float,
        temperature: Float,
        seed: UInt32
    ) {
        let exposure = [exposureTime, iso, aperture].map { $0 ?? 0 }
        let known = exposure.allSatisfy { $0.isFinite && $0 > 0 }
        self.init(
            camera: settings.camera.rawValue,
            zoom: settings.zoom,
            metadata_valid: known ? 1 : 0,
            exposure_time_s: known ? exposure[0] : 0,
            iso: known ? exposure[1] : 0,
            aperture: known ? exposure[2] : 0,
            flash_fired: flashFired ? 1 : 0,
            // 26 mm is the main camera of the iPhone 16.
            focal_length_35mm_capture: focalLength35mm.isFinite && focalLength35mm > 0 ? focalLength35mm : 26,
            temperature_k: temperature.isFinite ? max(0, temperature) : 0,
            seed: seed
        )
    }
}

/// The live viewfinder pipeline: 480x640 portrait output, created once at app start.
final class PreviewPipeline {
    static let width: UInt32 = 480
    static let height: UInt32 = 640

    let queue = DispatchQueue(label: "co.aidanpinard.overshoot.preview")
    private let pipeline: OpaquePointer

    init() {
        guard let pipeline = overshoot_preview_create(Self.width, Self.height, 2) else {
            // 3 MB failing means the device cannot run the app at all.
            fatalError("overshoot_preview_create failed")
        }
        self.pipeline = pipeline
    }

    deinit { overshoot_pipeline_destroy(pipeline) }

    /// Call on `queue` only. The result's pixels are valid until the next call.
    func process(_ source: inout overshoot_source_bgra8, _ frame: inout overshoot_frame) -> overshoot_result {
        dispatchPrecondition(condition: .onQueue(queue))
        var result = overshoot_result()
        overshoot_preview_process(pipeline, &source, &frame, &result)
        return result
    }
}

/// The full-resolution pipeline (about 450 MB). Created for a photo, kept for the next one of a
/// burst, and released after 30 idle seconds, in the background or when iOS runs low on memory.
final class StillPipeline {
    static let queue = DispatchQueue(label: "co.aidanpinard.overshoot.still")
    private static var shared: StillPipeline?
    private static var idleRelease: DispatchWorkItem?

    static let stagingWidthMax = 4032
    static let stagingHeightMax = 3024

    private let pipeline: OpaquePointer

    private init(pipeline: OpaquePointer) { self.pipeline = pipeline }

    deinit { overshoot_pipeline_destroy(pipeline) }

    /// Call on `queue` only. Returns nil when the memory is not available.
    static func acquire() -> StillPipeline? {
        dispatchPrecondition(condition: .onQueue(queue))
        idleRelease?.cancel()
        let release = DispatchWorkItem { shared = nil }
        idleRelease = release
        queue.asyncAfter(deadline: .now() + 30, execute: release)
        if let shared { return shared }
        guard let pipeline = overshoot_still_create(5) else { return nil }
        shared = StillPipeline(pipeline: pipeline)
        return shared
    }

    static func release() {
        queue.async { shared = nil }
    }

    func staging(width: Int, height: Int) -> UnsafeMutableRawPointer {
        dispatchPrecondition(condition: .onQueue(Self.queue))
        return overshoot_still_staging(pipeline, UInt32(width), UInt32(height))
    }

    func process(width: Int, height: Int, frame: inout overshoot_frame) -> overshoot_result {
        dispatchPrecondition(condition: .onQueue(Self.queue))
        var result = overshoot_result()
        overshoot_still_process(pipeline, UInt32(width), UInt32(height), &frame, &result)
        return result
    }

    /// The last photo, with what was drawn on it, as the file its camera would write.
    func encode(orientation: Int, date: Date, flash: FlashMode) -> Data? {
        dispatchPrecondition(condition: .onQueue(Self.queue))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let mode: UInt32 = switch flash {
        case .auto: 0
        case .on: 1
        case .off: 2
        }
        return formatter.string(from: date).withCString { timestamp in
            var photo = overshoot_photo(orientation: UInt32(orientation), timestamp: timestamp, flash_mode: mode)
            var bytes: UnsafePointer<UInt8>?
            let count = overshoot_still_encode(pipeline, &photo, &bytes)
            guard count > 0, let bytes else { return nil }
            return Data(bytes: bytes, count: Int(count))
        }
    }
}
