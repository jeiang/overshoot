import Metal
import OvershootCore

/// Renders viewfinder frames on the GPU with the passes of `Viewfinder.msl`. The core decides the
/// look; this class only runs the passes that the look needs.
final class ViewfinderRenderer {
    let device: MTLDevice
    let commands: MTLCommandQueue
    private let passes: [Pass: MTLComputePipelineState]
    private var pictures: Pictures?

    private enum Pass: String, CaseIterable {
        case remap, blur, fadeToCorners = "fade_to_corners", measureExcess = "measure_excess"
        case gatherBloom = "gather_bloom", develop, reduceNoise = "reduce_noise", finish, compress
    }

    /// Working memory for one picture size.
    private struct Pictures {
        let width: Int
        let height: Int
        let full: [MTLTexture]
        let small: [MTLTexture]
        let excess: MTLBuffer
    }

    /// Below this many pixels the core's blurs only copy.
    private static let sigmaMin: Float = 0.3

    /// Takes the source of `Viewfinder.msl`.
    init(device: MTLDevice, shader: String) throws {
        self.device = device
        guard let commands = device.makeCommandQueue() else { throw CocoaError(.featureUnsupported) }
        self.commands = commands
        let library = try device.makeLibrary(source: shader, options: nil)
        passes = try Dictionary(uniqueKeysWithValues: Pass.allCases.map { pass in
            guard let function = library.makeFunction(name: pass.rawValue) else { throw CocoaError(.featureUnsupported) }
            return (pass, try device.makeComputePipelineState(function: function))
        })
    }

    /// Adds the passes for one frame. `source` holds sRGB pixels that the GPU reads as linear light;
    /// each target gets the finished picture and has the size that the look says.
    func encode(_ look: overshoot_look, source: MTLTexture, targets: [MTLTexture], into buffer: MTLCommandBuffer) {
        guard let encoder = buffer.makeComputeCommandEncoder(),
              let pictures = pictures(width: Int(look.geometry.output_width), height: Int(look.geometry.output_height))
        else { return }
        var look = look
        encoder.setBytes(&look, length: MemoryLayout<overshoot_look>.size, index: 0)
        encoder.setBuffer(pictures.excess, offset: 0, index: 1)
        let run = { (pass: Pass, textures: [MTLTexture], size: MTLSize) in
            let state = self.passes[pass]!
            encoder.setComputePipelineState(state)
            encoder.setTextures(textures, range: 0..<textures.count)
            // Compression works in the codec's squares.
            let width = pass == .compress ? 16 : min(state.threadExecutionWidth, size.width)
            let height = pass == .compress ? 16 : min(state.maxTotalThreadsPerThreadgroup / width, size.height)
            encoder.dispatchThreads(size, threadsPerThreadgroup: MTLSize(width: width, height: height, depth: 1))
        }
        let blur = { (source: MTLTexture, scratch: MTLTexture, target: MTLTexture, sigma: Float) in
            var sigma = sigma
            encoder.setBytes(&sigma, length: MemoryLayout<Float>.size, index: 0)
            for (from, to, direction) in [(source, scratch, SIMD2<Int32>(1, 0)), (scratch, target, SIMD2<Int32>(0, 1))] {
                var direction = direction
                encoder.setBytes(&direction, length: MemoryLayout<SIMD2<Int32>>.size, index: 1)
                run(.blur, [from, to], MTLSize(width: to.width, height: to.height, depth: 1))
            }
            encoder.setBytes(&look, length: MemoryLayout<overshoot_look>.size, index: 0)
            encoder.setBuffer(pictures.excess, offset: 0, index: 1)
        }
        let full = MTLSize(width: pictures.width, height: pictures.height, depth: 1)
        let small = MTLSize(width: pictures.small[0].width, height: pictures.small[0].height, depth: 1)
        var (light, a, b, c) = (pictures.full[0], pictures.full[1], pictures.full[2], pictures.full[3])

        run(.remap, [source, light], full)
        if look.blur_sigma_px_center >= Self.sigmaMin {
            blur(light, b, a, look.blur_sigma_px_center)
            swap(&light, &a)
        }
        if look.blur_sigma_px_corner_added >= Self.sigmaMin {
            blur(light, b, a, look.blur_sigma_px_corner_added)
            run(.fadeToCorners, [light, a, b], full)
            swap(&light, &b)
        }
        run(.measureExcess, [light], MTLSize(width: max(pictures.width, pictures.height), height: 1, depth: 1))
        run(.gatherBloom, [light, pictures.small[0]], small)
        blur(pictures.small[0], pictures.small[1], pictures.small[2], look.bloom_sigma_px / 8)
        run(.develop, [light, pictures.small[2], a], full)
        let softColour = look.nr_chroma_sigma_px >= Self.sigmaMin
        if softColour { blur(a, c, b, look.nr_chroma_sigma_px) }
        run(.reduceNoise, [a, softColour ? b : a, light], full)
        let sharpen = look.sharpen_sigma_px >= Self.sigmaMin
        if sharpen { blur(light, a, b, look.sharpen_sigma_px) }
        let blocks = look.block_steps.0.0 > 0
        for target in blocks ? [a] : targets { run(.finish, [light, sharpen ? b : light, target], full) }
        if blocks { for target in targets { run(.compress, [a, target], full) } }
        encoder.endEncoding()
    }

    private func pictures(width: Int, height: Int) -> Pictures? {
        if let pictures, pictures.width == width, pictures.height == height { return pictures }
        func textures(_ count: Int, width: Int, height: Int) -> [MTLTexture] {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false
            )
            descriptor.usage = [.shaderRead, .shaderWrite]
            descriptor.storageMode = .private
            return (0..<count).compactMap { _ in device.makeTexture(descriptor: descriptor) }
        }
        let full = textures(4, width: width, height: height)
        // The core's bloom planes are eight times smaller.
        let small = textures(3, width: (width + 7) / 8, height: (height + 7) / 8)
        guard full.count == 4, small.count == 3,
              let excess = device.makeBuffer(length: max(width, height) * MemoryLayout<Float>.size, options: .storageModePrivate)
        else { return nil }
        pictures = Pictures(width: width, height: height, full: full, small: small, excess: excess)
        return pictures
    }
}
