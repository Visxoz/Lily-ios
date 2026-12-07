import AVFoundation
import SwiftUI
import YTMCore

/// The card lit as sung, a silent H.264 clip. SwiftUI draws only on the main actor, so the still parts are drawn once
/// and only the lines each frame, laid over them in the encoder's own buffers
enum LyricVideo {
    static let fps: Int32 = 30

    private static let failed = YTMError(.refused, String(localized: "The video couldn't be made."))

    /// A new file named for the song in a tmp folder of its own, which the caller discards once shared or saved,
    /// gone again if cancelled or failed
    static func write(_ card: LyricCard, clip: Range<Double>) async throws -> URL {
        let scale = LyricCard.exportScale
        let width = Int(card.shape.size.width * scale), height = Int(card.shape.size.height * scale)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        // AirDrop and Files show the name, a leading dot would hide it and a long one fails the writer
        let name = card.shared.track.title.replacing(/[\/:]/, with: "-").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let url = folder.appending(path: "\(name.isEmpty ? "Lily" : String(name.prefix(60))).mp4")
        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mp4) } catch {
            discard(url)
            throw error
        }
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
            var still = card
            still.layer = .still
            guard let background = AppModel.render(still)?.cgImage, let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw failed }
            var lines = card
            lines.layer = .lines
            // An image as the still is, as drawing into the buffer itself puts glyphs a point or so off
            let renderer = ImageRenderer(content: lines)
            renderer.scale = scale
            let bounds = CGRect(x: 0, y: 0, width: width, height: height)
            let count = max(1, Int(((clip.upperBound - clip.lowerBound) * Double(fps)).rounded(.up)))
            for frame in 0..<count {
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
                lines.time = clip.lowerBound + Double(frame) / Double(fps)
                renderer.content = lines
                guard let lit = autoreleasepool(invoking: { renderer.cgImage }) else { throw failed }
                CVPixelBufferLockBaseAddress(buffer, [])
                let context = CGContext(
                    data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                    bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                )
                context?.draw(background, in: bounds)
                context?.draw(lit, in: bounds)
                CVPixelBufferUnlockBaseAddress(buffer, [])
                guard context != nil, adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else {
                    throw writer.error ?? failed
                }
                await Task.yield()
            }
            input.markAsFinished()
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? failed }
            return url
        } catch {
            if writer.status == .writing { writer.cancelWriting() }
            discard(url)
            throw error
        }
    }

    /// Removes a clip from `write` with its folder, from any thread
    nonisolated static func discard(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}
