import AVFoundation

/// Writes one movie from the viewfinder's pictures and the microphone's sound. Use it on one queue.
///
/// The writer takes pictures and sound in turns, so each has a queue in which it waits for the other.
final class MovieRecorder {
    struct Format {
        var width: Int
        var height: Int
        var framesPerSecond: Int
        /// Samples per second; nil records no sound.
        var soundRate: Int?
        var make: String
        var model: String
        var date: Date
        /// Turns the pictures upright.
        var rotation: CGFloat
    }

    private let writer: AVAssetWriter
    private let receiver: AVAssetWriterInput.PixelBufferReceiver
    private let pictures: AsyncStream<(CVPixelBuffer, CMTime)>.Continuation
    private let sound: AsyncStream<CMSampleBuffer>.Continuation
    private var tracks: [Task<Void, Error>] = []
    private var hasPicture = false

    init(_ format: Format) throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        self.writer = writer
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: format.width,
            AVVideoHeightKey: format.height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                // 4 Mbit/s for 640x480 at 30 frames per second, as phones of the time recorded. With less
                // than 1 Mbit/s H.264 smooths away the blocks of the smallest movies.
                AVVideoAverageBitRateKey: max(1_000_000, format.width * format.height * format.framesPerSecond * 4 / 9),
                AVVideoExpectedSourceFrameRateKey: format.framesPerSecond,
            ],
        ])
        video.transform = CGAffineTransform(rotationAngle: format.rotation)
        receiver = writer.inputPixelBufferReceiver(for: video, pixelBufferAttributes: .init(
            pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
            size: .init(width: format.width, height: format.height),
            compatibility: .metalTexture
        ))
        let soundReceiver = format.soundRate.map { rate in
            writer.inputReceiver(for: AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 1, AVSampleRateKey: rate,
            ]))
        }
        writer.metadata = [
            (AVMetadataIdentifier.quickTimeMetadataMake, format.make),
            (.quickTimeMetadataModel, format.model),
            (.quickTimeMetadataCreationDate, format.date.ISO8601Format()),
        ].map { identifier, value in
            let item = AVMutableMetadataItem()
            item.identifier = identifier
            item.value = value as NSString
            return item
        }
        // Pictures usually wait a second for their sound. Two seconds are 75 MB at 640x480 and 220 MB
        // at 1280x720; a writer that falls further behind loses pictures.
        let (pictureQueue, pictures) = AsyncStream.makeStream(of: (CVPixelBuffer, CMTime).self, bufferingPolicy: .bufferingOldest(60))
        let (soundQueue, sound) = AsyncStream.makeStream(of: CMSampleBuffer.self, bufferingPolicy: .bufferingOldest(200))
        self.pictures = pictures
        self.sound = sound
        try writer.start()
        tracks.append(Task { [receiver] in
            defer { receiver.finish() }
            for await (picture, time) in pictureQueue { try await receiver.append(CVReadOnlyPixelBuffer(unsafeBuffer: picture), with: time) }
        })
        if let soundReceiver {
            tracks.append(Task {
                defer { soundReceiver.finish() }
                for await buffer in soundQueue { try await soundReceiver.append(CMReadySampleBuffer(unsafeBuffer: buffer)) }
            })
        }
    }

    /// A buffer to draw the picture of this time into, for `append`.
    func buffer(at time: CMTime) -> CVPixelBuffer? {
        guard let buffer = try? receiver.pixelBufferPool?.makeMutablePixelBuffer().withUnsafeBuffer({ $0 }) else { return nil }
        // Without these tags the writer converts the colours.
        for (key, value) in [
            (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2),
        ] {
            CVBufferSetAttachment(buffer, key, value, .shouldPropagate)
        }
        if !hasPicture { writer.startSession(atSourceTime: time) }
        hasPicture = true
        return buffer
    }

    func append(_ picture: CVPixelBuffer, at time: CMTime) { pictures.yield((picture, time)) }

    func append(sound buffer: CMSampleBuffer) {
        // The movie begins with its first picture.
        if hasPicture { sound.yield(buffer) }
    }

    /// The finished file. Throws for a movie without a picture.
    func finish() async throws -> URL {
        pictures.finish()
        sound.finish()
        for track in tracks { try await track.value }
        guard hasPicture else {
            writer.cancelWriting()
            throw CocoaError(.fileWriteUnknown)
        }
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        return writer.outputURL
    }
}
