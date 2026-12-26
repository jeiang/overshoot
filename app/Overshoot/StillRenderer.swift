import AVFoundation
import CoreImage
import ImageIO
import OvershootCore
import UIKit
import UniformTypeIdentifiers
import os

enum StillError: String, Error {
    case memory = "Close other apps and try again"
    case unreadable = "Cannot read the photo"
    case encoding = "Cannot encode the photo"
}

/// Turns one `AVCapturePhoto` into the emulated camera's JPEG and saves it. Runs on
/// `StillPipeline.queue`.
enum StillRenderer {
    private static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    /// Caching intermediates would hold on to 200 MB of a photo that is rendered once.
    private static let context = CIContext(options: [.workingColorSpace: linear, .cacheIntermediates: false])

    /// A finished photo that is not saved yet. Its pixels are still in the pipeline.
    struct Still {
        let pipeline: StillPipeline
        /// Upright, and no larger than the viewfinder needs.
        let display: UIImage
        let orientation: Int
        let dump: String?
    }

    static func develop(
        photo: AVCapturePhoto,
        settings: CaptureSettings,
        date: Date,
        orientation: Int,
        previewFocalLength35mm: Float
    ) throws -> Still {
        dispatchPrecondition(condition: .onQueue(StillPipeline.queue))
        guard let pipeline = StillPipeline.acquire() else { throw StillError.memory }
        guard let (image, temperature) = decode(photo) else { throw StillError.unreadable }
        let width = Int(image.extent.width)
        let height = Int(image.extent.height)
        let staging = pipeline.staging(width: width, height: height)
        try render(image, into: staging, width: width, height: height)
        var frame = makeFrame(photo: photo, settings: settings, temperature: temperature, previewFocalLength35mm: previewFocalLength35mm)
        let dump = CaptureDump.writeInput(staging: staging, width: width, height: height, frame: frame)
        let start = Date()
        let result = pipeline.process(width: width, height: height, frame: &frame)
        Logger.capture.info("still processing took \(Date().timeIntervalSince(start), format: .fixed(precision: 3)) s")
        // The stamp goes straight into the pipeline's pixels, which the encoder then reads.
        guard let bitmap = RGBAImage.context(result.output_rgba, width: Int(result.output_width), height: Int(result.output_height)) else {
            throw StillError.memory
        }
        if settings.dateStamp != .off {
            settings.camera.stamp?.draw(in: bitmap, date: date, includeTime: settings.dateStamp == .dateTime, orientation: orientation)
        }
        guard let display = display(of: bitmap, orientation: orientation) else { throw StillError.memory }
        return Still(pipeline: pipeline, display: display, orientation: orientation, dump: dump)
    }

    static func save(_ still: Still, settings: CaptureSettings, date: Date) throws {
        guard let jpeg = still.pipeline.encode(orientation: still.orientation, date: date, flash: settings.flash) else {
            throw StillError.encoding
        }
        CaptureDump.writeOutput(name: still.dump, jpeg: jpeg)
        var photos = [jpeg]
        if settings.facebookCopy, let copy = facebookCopy(of: jpeg) { photos.append(copy) }
        try PhotoLibrary.save(photos, date: date)
    }

    /// A copy that outlives the pipeline's pixels.
    private static func display(of bitmap: CGContext, orientation: Int) -> UIImage? {
        guard let full = bitmap.makeImage() else { return nil }
        let scale = 1600 / CGFloat(max(full.width, full.height))
        let width = Int(CGFloat(full.width) * scale)
        let height = Int(CGFloat(full.height) * scale)
        guard let small = RGBAImage.context(nil, width: width, height: height) else { return nil }
        small.interpolationQuality = .high
        small.draw(full, in: CGRect(x: 0, y: 0, width: width, height: height))
        return small.makeImage().map { UIImage(cgImage: $0, scale: 1, orientation: uiOrientation(exif: orientation)) }
    }

    /// Fills the staging buffer. iOS rejects GPU work from the background, so a GPU render counts only
    /// when it began and ended in the foreground; otherwise the CPU renders.
    private static func render(_ image: CIImage, into staging: UnsafeMutableRawPointer, width: Int, height: Int) throws {
        let destination = CIRenderDestination(bitmapData: staging, width: width, height: height, bytesPerRow: width * 8, format: .RGBAh)
        destination.colorSpace = linear
        // Flipped puts the top row first in memory.
        destination.isFlipped = true
        func render(with context: CIContext) throws {
            _ = try context.startTask(toRender: image, to: destination).waitUntilCompleted()
        }
        func inForeground() -> Bool { DispatchQueue.main.sync { UIApplication.shared.applicationState != .background } }
        if inForeground(), (try? render(with: context)) != nil, inForeground() { return }
        Logger.capture.info("rendering on the CPU")
        try render(with: CIContext(options: [.workingColorSpace: linear, .useSoftwareRenderer: true]))
    }

    /// Linear-light image in sensor orientation at most 4032x3024, with the scene's white-balance
    /// temperature when known (0 otherwise).
    private static func decode(_ photo: AVCapturePhoto) -> (CIImage, Float)? {
        guard let data = photo.fileDataRepresentation() else { return nil }
        var image: CIImage
        var temperature: Float = 0
        if photo.isRawPhoto {
            guard let filter = CIRAWFilter(imageData: data, identifierHint: nil) else { return nil }
            filter.boostAmount = 0
            filter.localToneMapAmount = 0
            filter.extendedDynamicRangeAmount = 0
            filter.isGamutMappingEnabled = false
            // The emulated camera does its own sharpening.
            filter.sharpnessAmount = 0
            filter.detailAmount = 0
            filter.contrastAmount = 0
            filter.moireReductionAmount = 0
            filter.orientation = .up
            temperature = filter.neutralTemperature
            guard let output = filter.outputImage else { return nil }
            image = output
        } else {
            guard let decoded = CIImage(data: data) else { return nil }
            image = decoded
        }
        let scale = min(1, CGFloat(StillPipeline.stagingWidthMax) / image.extent.width,
                        CGFloat(StillPipeline.stagingHeightMax) / image.extent.height)
        if scale < 1 {
            image = image.applyingFilter("CILanczosScaleTransform", parameters: [
                kCIInputScaleKey: scale,
                kCIInputAspectRatioKey: 1.0,
            ])
        }
        let integral = image.extent.integral
        let width = min(integral.width, CGFloat(StillPipeline.stagingWidthMax))
        let height = min(integral.height, CGFloat(StillPipeline.stagingHeightMax))
        image = image.transformed(by: CGAffineTransform(translationX: -integral.minX, y: -integral.minY))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        return (image, temperature)
    }

    private static func makeFrame(
        photo: AVCapturePhoto,
        settings: CaptureSettings,
        temperature: Float,
        previewFocalLength35mm: Float
    ) -> overshoot_frame {
        let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let exposure = (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.floatValue
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue
        let aperture = (exif[kCGImagePropertyExifFNumber as String] as? NSNumber)?.floatValue
        let focal = (exif[kCGImagePropertyExifFocalLenIn35mmFilm as String] as? NSNumber)?.floatValue
        return overshoot_frame(
            settings: settings,
            exposureTime: exposure,
            iso: iso,
            aperture: aperture,
            flashFired: photo.resolvedSettings.isFlashEnabled,
            focalLength35mm: focal.flatMap { $0 > 0 ? $0 : nil } ?? previewFocalLength35mm,
            temperature: temperature,
            seed: UInt32(truncatingIfNeeded: Int64(photo.timestamp.value)),
            movie: false
        )
    }

    /// Reproduces 2010 Facebook resizing: at most 720 px on the long side, quality 0.85, no
    /// metadata.
    private static func facebookCopy(of jpeg: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: 720,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, thumbnail, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    private static func uiOrientation(exif: Int) -> UIImage.Orientation {
        switch exif {
        case 6: .right
        case 3: .down
        case 8: .left
        default: .up
        }
    }
}
