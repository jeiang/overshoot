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
    private static let context = CIContext(options: [.workingColorSpace: linear])

    /// A finished photo that is not saved yet.
    struct Still {
        let image: CGImage
        /// Upright, and no larger than the viewfinder needs.
        let display: UIImage
        let properties: [CFString: Any]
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
        let outputWidth = Int(result.output_width)
        let outputHeight = Int(result.output_height)
        guard let bitmap = RGBAImage.context(width: outputWidth, height: outputHeight), let data = bitmap.data else {
            throw StillError.memory
        }
        data.copyMemory(from: result.output_rgba, byteCount: outputWidth * outputHeight * 4)
        if settings.camera.hasDateStamp, settings.dateStamp != .off {
            DateStamp.draw(in: bitmap, date: date, includeTime: settings.dateStamp == .dateTime, orientation: orientation)
        }
        guard let cgImage = bitmap.makeImage() else { throw StillError.memory }
        let properties = PhotoMetadata.properties(
            camera: settings.camera,
            result: result,
            orientation: orientation,
            date: date,
            flashMode: settings.flash,
            flashFired: photo.resolvedSettings.isFlashEnabled
        )
        let upright = UIImage(cgImage: cgImage, scale: 1, orientation: uiOrientation(exif: orientation))
        let scale = 1600 / max(upright.size.width, upright.size.height)
        let size = CGSize(width: upright.size.width * scale, height: upright.size.height * scale)
        return Still(image: cgImage, display: upright.preparingThumbnail(of: size) ?? upright, properties: properties, dump: dump)
    }

    static func save(_ still: Still, settings: CaptureSettings, date: Date) throws {
        guard let jpeg = encodeJPEG(still.image, quality: CGFloat(settings.camera.info.jpeg_quality), properties: still.properties) else {
            throw StillError.encoding
        }
        CaptureDump.writeOutput(name: still.dump, jpeg: jpeg)
        var photos = [jpeg]
        if settings.facebookCopy, let copy = facebookCopy(of: jpeg) { photos.append(copy) }
        try PhotoLibrary.save(photos, date: date)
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

    /// Linear-light image in sensor orientation at most 4032x3024 and exactly 4:3, with the
    /// scene's white-balance temperature when known (0 otherwise).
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
            filter.orientation = .up
            temperature = filter.neutralTemperature
            guard let output = filter.outputImage else { return nil }
            image = output
        } else {
            guard let decoded = CIImage(data: data) else { return nil }
            image = decoded
        }
        image = cropToFourThree(image)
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

    /// The core requires the source and output aspect ratios to match; the cameras are 4:3.
    private static func cropToFourThree(_ image: CIImage) -> CIImage {
        let extent = image.extent
        let landscape = extent.width >= extent.height
        let ratio: CGFloat = landscape ? 4.0 / 3.0 : 3.0 / 4.0
        var crop = extent
        if extent.width / extent.height > ratio {
            crop.size.width = (extent.height * ratio).rounded(.down)
            crop.origin.x += ((extent.width - crop.width) / 2).rounded(.down)
        } else {
            crop.size.height = (extent.width / ratio).rounded(.down)
            crop.origin.y += ((extent.height - crop.height) / 2).rounded(.down)
        }
        return image.cropped(to: crop)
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
            seed: UInt32(truncatingIfNeeded: Int64(photo.timestamp.value))
        )
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat, properties: [CFString: Any]) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        var options = properties
        options[kCGImageDestinationLossyCompressionQuality] = quality
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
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
        return encodeJPEG(thumbnail, quality: 0.85, properties: [:])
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
