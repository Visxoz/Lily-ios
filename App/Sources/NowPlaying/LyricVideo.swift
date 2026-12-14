import AVFoundation
import SwiftUI
import YTMCore

/// The card lit as sung, a silent H.264 clip. SwiftUI draws only on the main actor, so the still parts are drawn once
/// and only the lines each frame, laid over them in the encoder's own buffers
enum LyricVideo {
    nonisolated static let fps: Int32 = 30

    private nonisolated static let failed = YTMError(.refused, String(localized: "The video couldn't be made."))

    private nonisolated struct Frame: Sendable {
        let index: Int
        /// Nil when the lines haven't changed since the frame before
        let lit: CGImage?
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
            var lastTime: Double?
            do {
                var frame = 0
                for await _ in slots {
                    try Task.checkCancellation()
                    let time = clip.lowerBound + Double(frame) / Double(fps)
                    let dirty = lastTime.map { previous in card.shared.lines.contains { $0.changes(from: previous, to: time) } } ?? true
                    let lit: CGImage?
                    if dirty {
                        lines.time = time
                        renderer.content = lines
                        guard let rendered = autoreleasepool(invoking: { renderer.cgImage }) else { throw failed }
                        lit = rendered
                        lastTime = time
                    } else {
                        lit = nil
                    }
                    sendFrame.yield(Frame(index: frame, lit: lit))
                    frame += 1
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
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        do {
            guard writer.startWriting() else { throw writer.error ?? failed }
            writer.startSession(atSourceTime: .zero)
            guard let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw failed }
            let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            var cachedStride = 0
            var backgroundBytes: [UInt8] = []
            var compositeBytes: [UInt8] = []
            var lastLit: CGImage?
            for await frame in frames {
                defer { releaseSlot.yield() }
                try Task.checkCancellation()
                // As fast as the encoder takes them
                while !input.isReadyForMoreMediaData {
                    // A writer that failed, say on a full disk, is never ready again
                    guard writer.status == .writing else { throw writer.error ?? failed }
                    try await Task.sleep(for: .milliseconds(5))
                }
                var made: CVPixelBuffer?
                if let pool = adaptor.pixelBufferPool { CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) }
                guard let buffer = made else { throw writer.error ?? failed }
                let stride = CVPixelBufferGetBytesPerRow(buffer)
                let byteCount = stride * height
                let strideChanged = stride != cachedStride
                if strideChanged {
                    // Rasterise the still once into matching BGRA rows so frames blit with memcpy
                    backgroundBytes = [UInt8](repeating: 0, count: byteCount)
                    let ok = backgroundBytes.withUnsafeMutableBytes { raw -> Bool in
                        guard let base = raw.baseAddress,
                              let context = CGContext(
                                  data: base, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: stride, space: space, bitmapInfo: bitmapInfo
                              )
                        else { return false }
                        context.draw(background, in: bounds)
                        return true
                    }
                    guard ok else { throw failed }
                    compositeBytes = backgroundBytes
                    cachedStride = stride
                }
                if let lit = frame.lit { lastLit = lit }
                // Re-composite the last lines if a pool buffer ever changes row stride on a static frame
                if let lit = frame.lit ?? (strideChanged ? lastLit : nil) {
                    let ok = compositeBytes.withUnsafeMutableBytes { raw -> Bool in
                        guard let base = raw.baseAddress else { return false }
                        backgroundBytes.withUnsafeBytes { src in
                            if let from = src.baseAddress { base.copyMemory(from: from, byteCount: byteCount) }
                        }
                        guard let context = CGContext(
                            data: base, width: width, height: height, bitsPerComponent: 8,
                            bytesPerRow: stride, space: space, bitmapInfo: bitmapInfo
                        ) else { return false }
                        context.draw(lit, in: bounds)
                        return true
                    }
                    guard ok else { throw failed }
                }
                CVPixelBufferLockBaseAddress(buffer, [])
                let copied: Bool = if let dest = CVPixelBufferGetBaseAddress(buffer) {
                    compositeBytes.withUnsafeBytes { raw in
                        guard let src = raw.baseAddress else { return false }
                        dest.copyMemory(from: src, byteCount: byteCount)
                        return true
                    }
                } else {
                    false
                }
                CVPixelBufferUnlockBaseAddress(buffer, [])
                guard copied, adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame.index), timescale: fps)) else {
                    throw writer.error ?? failed
                }
            }
            try Task.checkCancellation()
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? failed }
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            throw error
        }
    }

    /// Removes a clip from `write` with its folder, from any thread
    nonisolated static func discard(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
