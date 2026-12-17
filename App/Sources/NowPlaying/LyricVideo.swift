import AVFoundation
import SwiftUI
import YTMCore

/// The card lit as sung, a silent H.264 clip. SwiftUI draws only on the main actor, so the still parts are drawn once
/// and only the lines each frame, laid over them in the encoder's own buffers
enum LyricVideo {
    nonisolated static let fps: Int32 = 30

    private nonisolated static let failed = YTMError(.refused, String(localized: "The video couldn't be made."))

    private nonisolated struct Frame: Sendable {
        let indices: Range<Int>
        let lit: CGImage
    }

    /// A new file named for the song in a tmp folder of its own, which the caller discards once shared or saved,
    /// gone again if cancelled or failed
    static func write(_ card: LyricCard, clip: Range<Double>) async throws -> URL {
        let scale = LyricCard.exportScale
        let width = Int(card.shape.size.width * scale), height = Int(card.shape.size.height * scale)
        let url = try URL.sharedFile(named: card.shared.track.title, extension: "mp4")
        var still = card
        still.layer = .still
        guard let background = LyricExport.renderCGImage(still) else {
            discard(url)
            throw failed
        }
        let (frames, sendFrame) = AsyncStream.makeStream(of: Frame.self)
        let (slots, releaseSlot) = AsyncStream.makeStream(of: Void.self)
        // Two slots overlap main-actor line drawing with off-main compositing and H.264 encoding
        releaseSlot.yield()
        releaseSlot.yield()
        let encoding = Task.detached {
            try await Self.encode(url: url, width: width, height: height, background: background, frames: frames, releaseSlot: releaseSlot)
        }
        let count = max(1, Int(((clip.upperBound - clip.lowerBound) * Double(fps)).rounded(.up)))
        return try await withTaskCancellationHandler {
            // An image as the still is, as drawing into the buffer itself puts glyphs a point or so off
            var lines = card
            lines.layer = .lines
            let renderer = ImageRenderer(content: lines)
            renderer.scale = scale
            func timestamp(_ index: Int) -> Double { clip.lowerBound + Double(index) / Double(fps) }
            do {
                var frame = 0
                for await _ in slots {
                    try Task.checkCancellation()
                    let time = timestamp(frame)
                    lines.time = time
                    renderer.content = lines
                    guard let rendered = autoreleasepool(invoking: { renderer.cgImage }) else { throw failed }
                    // Send a still stretch in one go so the encoder needn't wake the main actor for every frame
                    var end = frame + 1
                    while end < count {
                        try Task.checkCancellation()
                        let next = timestamp(end)
                        if card.shared.lines.contains(where: { $0.changes(from: time, to: next) }) { break }
                        end += 1
                    }
                    sendFrame.yield(Frame(indices: frame..<end, lit: rendered))
                    frame = end
                    if frame >= count { break }
                }
                try Task.checkCancellation()
                sendFrame.finish()
                try await encoding.value
                try Task.checkCancellation()
                return url
            } catch {
                sendFrame.finish()
                releaseSlot.finish()
                encoding.cancel()
                _ = try? await encoding.value
                discard(url)
                throw error
            }
        } onCancel: {
            sendFrame.finish()
            releaseSlot.finish()
            encoding.cancel()
        }
    }

    @concurrent
    private nonisolated static func encode(
        url: URL, width: Int, height: Int, background: CGImage,
        frames: AsyncStream<Frame>, releaseSlot: AsyncStream<Void>.Continuation
    ) async throws {
        defer { releaseSlot.finish() }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 8_000_000,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: fps,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        let attributes = CVPixelBufferCreationAttributes(
            pixelFormatType: CVPixelFormatType(rawValue: kCVPixelFormatType_32BGRA),
            size: CVImageSize(width: width, height: height)
        )
        guard writer.canAdd(input) else { throw failed }
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        do {
            guard writer.startWriting() else { throw writer.error ?? failed }
            writer.startSession(atSourceTime: .zero)
            guard let pool = receiver.pixelBufferPool else { throw writer.error ?? failed }
            var canvas = try Canvas(background: background, width: width, height: height)
            for await frame in frames {
                defer { releaseSlot.yield() }
                try Task.checkCancellation()
                let picture = try canvas.draw(frame.lit, in: pool)
                // Between words the encoder can read the same picture at each new timestamp
                for index in frame.indices {
                    try Task.checkCancellation()
                    try await receiver.append(picture, with: CMTime(value: CMTimeValue(index), timescale: fps))
                }
            }
            try Task.checkCancellation()
            receiver.finish()
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? failed }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    /// Rasterise the still once in the encoder's row layout, then draw straight into its buffers
    private nonisolated struct Canvas {
        let background: CGImage
        let width: Int
        let height: Int
        let space: CGColorSpace
        private var still: CGContext?

        init(background: CGImage, width: Int, height: Int) throws {
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw failed }
            self.background = background
            self.width = width
            self.height = height
            self.space = space
        }

        mutating func draw(_ lines: CGImage, in pool: CVMutablePixelBuffer.Pool) throws -> CVReadOnlyPixelBuffer {
            var buffer = try pool.makeMutablePixelBuffer()
            try buffer.accessUnsafeMutableRawPlaneBytes { planes in
                guard let plane = planes.first, let base = plane.bytes.baseAddress else { throw failed }
                let stride = plane.properties.bytesPerRow
                guard stride >= width * 4, height <= plane.bytes.count / stride else { throw failed }
                let bounds = CGRect(x: 0, y: 0, width: width, height: height)
                if still?.bytesPerRow != stride {
                    still = try context(nil, stride: stride)
                    still?.draw(background, in: bounds)
                }
                guard let source = still?.data else { throw failed }
                base.copyMemory(from: source, byteCount: stride * height)
                try context(base, stride: stride).draw(lines, in: bounds)
            }
            return CVReadOnlyPixelBuffer(buffer)
        }

        private func context(_ data: UnsafeMutableRawPointer?, stride: Int) throws -> CGContext {
            guard let context = CGContext(
                data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { throw failed }
            return context
        }
    }

    /// Removes a clip from `write` with its folder, from any thread
    nonisolated static func discard(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
