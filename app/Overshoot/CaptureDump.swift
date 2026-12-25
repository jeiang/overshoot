import CoreGraphics
import Foundation
import ImageIO
import Metal
import OvershootCore
import UniformTypeIdentifiers
import os

/// Development aid, on only when the app is launched with `-dumpcapture`. Each capture writes to
/// the app's Documents: the linear staging input (`.f16`), the `overshoot-cli render` arguments
/// that reproduce it (`.args`), the saved JPEG, the camera's last live frame (`-live.png`) and the
/// viewfinder picture made from it (`-preview.png`).
/// Pull them with `xcrun devicectl device copy from --domain-type appDataContainer`.
enum CaptureDump {
    static let isEnabled = ProcessInfo.processInfo.arguments.contains("-dumpcapture")
    private static let lastPictures = OSAllocatedUnfairLock<[String: CGImage]>(initialState: [:])

    static func record(live: MTLTexture, preview: MTLTexture) {
        let bgra = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let pictures = [
            "live": image(of: live, layout: bgra),
            "preview": image(of: preview, layout: CGImageAlphaInfo.noneSkipLast.rawValue),
        ].compactMapValues(\.self)
        lastPictures.withLock { $0 = pictures }
    }

    private static func image(of texture: MTLTexture, layout: UInt32) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: texture.width, height: texture.height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: layout
        ), let data = context.data else { return nil }
        let region = MTLRegionMake2D(0, 0, texture.width, texture.height)
        texture.getBytes(data, bytesPerRow: context.bytesPerRow, from: region, mipmapLevel: 0)
        return context.makeImage()
    }

    private static var documents: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    /// A normal launch deletes earlier dumps, about 100 MB per capture.
    static func removeOldDumpsUnlessEnabled() {
        guard !isEnabled else { return }
        let files = (try? FileManager.default.contentsOfDirectory(at: documents, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.lastPathComponent.hasPrefix("capture-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Call before processing: the pipeline reuses the staging memory. Returns the file stem.
    static func writeInput(staging: UnsafeMutableRawPointer, width: Int, height: Int, frame: overshoot_frame) -> String? {
        guard isEnabled else { return nil }
        let name = "capture-\(Int(Date().timeIntervalSince1970))"
        var arguments = [
            "--camera", Camera(rawValue: frame.camera).cliName, "--width", "\(width)", "--height", "\(height)",
            "--zoom", "\(frame.zoom)", "--focal-length-35mm-capture", "\(frame.focal_length_35mm_capture)",
            "--temperature", "\(frame.temperature_k)", "--seed", "\(frame.seed)",
        ]
        if frame.metadata_valid != 0 {
            arguments += ["--exposure-time", "\(frame.exposure_time_s)", "--iso", "\(frame.iso)", "--aperture", "\(frame.aperture)"]
        }
        if frame.flash_fired != 0 { arguments.append("--flash") }
        do {
            try Data(bytes: staging, count: width * height * 8).write(to: documents.appendingPathComponent("\(name).f16"))
            try arguments.joined(separator: " ").write(to: documents.appendingPathComponent("\(name).args"), atomically: true, encoding: .utf8)
            for (kind, picture) in lastPictures.withLock({ $0 }) {
                guard let destination = CGImageDestinationCreateWithURL(
                    documents.appendingPathComponent("\(name)-\(kind).png") as CFURL, UTType.png.identifier as CFString, 1, nil
                ) else { continue }
                CGImageDestinationAddImage(destination, picture, nil)
                CGImageDestinationFinalize(destination)
            }
        } catch {
            Logger.capture.error("capture dump failed: \(error.localizedDescription)")
        }
        return name
    }

    static func writeOutput(name: String?, jpeg: Data) {
        guard let name else { return }
        do {
            try jpeg.write(to: documents.appendingPathComponent("\(name).jpg"))
        } catch {
            Logger.capture.error("capture dump failed: \(error.localizedDescription)")
        }
    }
}
