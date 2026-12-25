import Foundation
import Metal
import OvershootCore

// Renders synthetic viewfinder frames with the core on the CPU and with the app's shader on the GPU,
// and fails when a picture differs by more than rounding. Usage: compare <Viewfinder.msl>

let sourceWidth = 1080
let sourceHeight = 1440
let boxWidth: UInt32 = 480
let boxHeight: UInt32 = 640

/// Ramps of colour with fine texture and a lamp that blooms and smears, as BGRA.
func makeFrame() -> [UInt8] {
    var pixels = [UInt8](repeating: 255, count: sourceWidth * sourceHeight * 4)
    for y in 0..<sourceHeight {
        for x in 0..<sourceWidth {
            let texture = Double((x * 7 + y * 13) % 23) - 11
            let lamp = hypot(Double(x) - 700, Double(y) - 400) < 40
            let across = Double(x) / Double(sourceWidth)
            let down = Double(y) / Double(sourceHeight)
            let colour = [30 + 190 * across * down, 40 + 170 * down, 220 - 200 * across]
            for (channel, value) in colour.enumerated() {
                pixels[(y * sourceWidth + x) * 4 + channel] = lamp ? 255 : UInt8(value + texture)
            }
        }
    }
    return pixels
}

func texture(_ device: MTLDevice, _ format: MTLPixelFormat, width: Int, height: Int, usage: MTLTextureUsage) -> MTLTexture {
    let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
    descriptor.storageMode = .shared
    descriptor.usage = usage
    return device.makeTexture(descriptor: descriptor)!
}

let device = MTLCreateSystemDefaultDevice()!
let renderer = try ViewfinderRenderer(device: device, shader: String(contentsOfFile: CommandLine.arguments[1], encoding: .utf8))
let pixels = makeFrame()
let source = texture(device, .bgra8Unorm_srgb, width: sourceWidth, height: sourceHeight, usage: .shaderRead)
source.replace(
    region: MTLRegionMake2D(0, 0, sourceWidth, sourceHeight), mipmapLevel: 0, withBytes: pixels, bytesPerRow: sourceWidth * 4
)
let viewfinder = overshoot_preview_create(boxWidth, boxHeight, 4)
let movies = overshoot_preview_create(720, 1280, 4)
var failed = false

for camera in 0..<overshoot_camera_count() {
    let info = overshoot_camera_info_get(camera)
    for (zoom, iso, movie) in [(Float(0), Float(50), UInt32(0)), (0.5, 400, 0), (1, 3200, 0), (0, 200, 1)] {
        if movie == 1, info.movie_frames_per_second == 0 { continue }
        let pipeline = movie == 1 ? movies : viewfinder
        var frame = overshoot_frame(
            camera: camera, zoom: zoom, metadata_valid: 1, exposure_time_s: 1.0 / 100, iso: iso, aperture: 1.6,
            flash_fired: 0, focal_length_35mm_capture: 26, temperature_k: 3400, seed: camera + 1,
            movie: movie
        )
        var result = overshoot_result()
        var look = overshoot_look()
        pixels.withUnsafeBufferPointer { bytes in
            var input = overshoot_source_bgra8(
                pixels: bytes.baseAddress!, width: UInt32(sourceWidth), height: UInt32(sourceHeight), row_bytes: UInt32(sourceWidth * 4)
            )
            overshoot_preview_process(pipeline, &input, &frame, &result)
            _ = overshoot_preview_look(&input, &frame, boxWidth, boxHeight, &look)
        }
        let width = Int(result.output_width)
        let height = Int(result.output_height)
        let target = texture(device, .rgba8Unorm, width: width, height: height, usage: [.shaderRead, .shaderWrite])
        let buffer = renderer.commands.makeCommandBuffer()!
        renderer.encode(look, source: source, targets: [target], into: buffer)
        buffer.commit()
        buffer.waitUntilCompleted()
        if let error = buffer.error { fatalError("\(error)") }
        var gpu = [UInt8](repeating: 0, count: width * height * 4)
        target.getBytes(&gpu, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        var histogram = [Int](repeating: 0, count: 256)
        for index in 0..<gpu.count where index % 4 != 3 {
            histogram[abs(Int(gpu[index]) - Int(result.output_rgba[index]))] += 1
        }
        let samples = width * height * 3
        let mean = Double(histogram.enumerated().reduce(0) { $0 + $1.offset * $1.element }) / Double(samples)
        // Rounding and the CPU's tone table may differ by a level or two.
        let far = Double(histogram[4...].reduce(0, +)) / Double(samples)
        // Where the two round a coefficient of a movie's block differently, the block moves by a step.
        let blocks = look.block_steps.0.0 > 0
        let passes = blocks ? mean < 0.7 && far < 0.1 : mean < 0.5 && far < 0.001
        failed = failed || !passes
        print(String(
            format: "%@ %-14s zoom %.1f %dx%d: mean difference %.3f, more than 3 levels %.3f%%, GPU %.2f ms",
            passes ? "ok  " : "FAIL", (String(cString: info.cli_name) as NSString).utf8String!,
            zoom, width, height, mean, far * 100, (buffer.gpuEndTime - buffer.gpuStartTime) * 1000
        ))
    }
}
exit(failed ? 1 : 0)
