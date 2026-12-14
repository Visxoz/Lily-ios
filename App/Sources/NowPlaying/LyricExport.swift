import Photos
import SwiftUI
import UniformTypeIdentifiers
import YTMCore

/// The lyric sheet's Save and Share, each making its own image or clip and leaving nothing in tmp
extension AppModel {
    /// Photos is asked first, so a refusal wastes no export
    func saveToPhotos(_ card: LyricCard, as format: LyricFormat) async throws {
        try await LyricExport.requirePhotosAccess()
        if format == .video, let clip = card.shared.clip {
            let url = try await LyricVideo.write(card, clip: clip)
            defer { LyricVideo.discard(url) }
            try Task.checkCancellation()
            try await LyricExport.add(video: url)
        } else {
            guard let image = LyricExport.image(card)?.cgImage else { throw LyricExport.failed }
            try await LyricExport.add(image: image)
        }
    }

    /// Through iOS's share sheet, rendering video previews after encoding at 1x to curb peak memory
    func share(_ card: LyricCard, as format: LyricFormat, closed: @escaping @MainActor () -> Void) async throws {
        if format == .video, let clip = card.shared.clip {
            let url = try await LyricVideo.write(card, clip: clip)
            // The sheet closed as the last frames went in
            guard !Task.isCancelled else {
                LyricVideo.discard(url)
                throw CancellationError()
            }
            let preview = LyricExport.image(card, scale: 1)
            share(file: url, preview: preview, title: card.shared.title, closed: closed)
            return
        }
        guard let image = LyricExport.image(card) else { throw LyricExport.failed }
        share(image, title: card.shared.title)
    }
}

/// Shared Photos authorisation, rendering and JPEG export for lyric cards and Replay stories
enum LyricExport {
    private nonisolated static let denied = YTMError(.refused, String(localized: "Lily can't add to Photos. Allow it in Settings."))
    nonisolated static let failed = YTMError(.refused, String(localized: "The image couldn't be made."))

    /// Asks for add-only Photos access first, allowing both full and limited access
    static func requirePhotosAccess() async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        try Task.checkCancellation()
        guard access == .authorized || access == .limited else { throw denied }
    }

    /// Still, every line lit
    fileprivate static func image(_ card: LyricCard, scale: CGFloat = LyricCard.exportScale) -> UIImage? {
        var card = card
        card.time = nil
        guard let cgImage = renderCGImage(card, scale: scale) else { return nil }
        return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
    }

    /// Renders an opaque snapshot straight to a CGImage inside an autorelease pool so transient buffers drop at once
    static func renderCGImage(_ view: some View, scale: CGFloat = LyricCard.exportScale) -> CGImage? {
        autoreleasepool {
            let renderer = ImageRenderer(content: view)
            renderer.scale = scale
            renderer.isOpaque = true
            return renderer.cgImage
        }
    }

    /// Encoded off the main actor as JPEG, far smaller and faster than PNG for an opaque card
    @concurrent static func add(image: CGImage) async throws {
        guard let jpeg = autoreleasepool(invoking: { ImagePipeline.jpeg(image, quality: 0.92) }) else { throw failed }
        try Task.checkCancellation()
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.uniformTypeIdentifier = UTType.jpeg.identifier
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: jpeg, options: options)
        }
    }

    /// Moved in rather than copied
    @concurrent fileprivate static func add(video url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = true
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
        }
    }
}
