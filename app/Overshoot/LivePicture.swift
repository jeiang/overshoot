import CoreVideo
import OvershootCore
import SwiftUI

/// The viewfinder's live picture: camera frames go through the GPU straight into a layer.
final class LivePicture {
    static let widthMax: UInt32 = 480
    static let heightMax: UInt32 = 640

    let layer = CAMetalLayer()
    private let renderer: ViewfinderRenderer
    private let textures: CVMetalTextureCache

    init() {
        var textures: CVMetalTextureCache?
        guard let device = MTLCreateSystemDefaultDevice(),
              CVMetalTextureCacheCreate(nil, nil, device, nil, &textures) == kCVReturnSuccess, let textures,
              let url = Bundle.main.url(forResource: "Viewfinder", withExtension: "msl"),
              let shader = try? String(contentsOf: url, encoding: .utf8),
              let renderer = try? ViewfinderRenderer(device: device, shader: shader)
        else { fatalError("the viewfinder's shader does not run on this device") }
        self.renderer = renderer
        self.textures = textures
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        layer.framebufferOnly = false
        layer.contentsGravity = .resizeAspect
        layer.isOpaque = true
    }

    /// Call on one queue only.
    func draw(_ frame: CVPixelBuffer, look: overshoot_look) {
        let width = Int(look.geometry.output_width)
        let height = Int(look.geometry.output_height)
        let size = CGSize(width: width, height: height)
        if layer.drawableSize != size { layer.drawableSize = size }
        var texture: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(
            nil, textures, frame, nil, .bgra8Unorm_srgb, CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame), 0, &texture
        )
        guard let texture, let source = CVMetalTextureGetTexture(texture),
              let drawable = layer.nextDrawable(),
              let commands = renderer.commands.makeCommandBuffer()
        else { return }
        let dump = CaptureDump.isEnabled ? dumpTexture(width: width, height: height) : nil
        renderer.encode(look, source: source, targets: [drawable.texture] + [dump].compactMap { $0 }, into: commands)
        commands.addCompletedHandler { _ in
            // The camera reuses the frame's memory once nothing holds it.
            withExtendedLifetime((frame, texture)) {}
            if let dump { CaptureDump.record(preview: dump) }
        }
        commands.present(drawable)
        commands.commit()
    }

    private func dumpTexture(width: Int, height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderWrite
        descriptor.storageMode = .shared
        return renderer.device.makeTexture(descriptor: descriptor)
    }
}

/// Shows the live picture's layer, fitted.
struct LivePictureView: UIViewRepresentable {
    let layer: CAMetalLayer

    func makeUIView(context: Context) -> LayerView { LayerView(hosting: layer) }
    func updateUIView(_ view: LayerView, context: Context) {}

    final class LayerView: UIView {
        private let hosted: CALayer

        init(hosting layer: CALayer) {
            hosted = layer
            super.init(frame: .zero)
            self.layer.addSublayer(layer)
        }

        @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not in a storyboard") }

        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted.frame = bounds
            CATransaction.commit()
        }
    }
}
