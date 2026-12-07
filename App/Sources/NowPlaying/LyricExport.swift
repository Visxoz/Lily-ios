import Photos
import SwiftUI
import YTMCore

/// The lyric sheet's Save and Share, each making its own image or clip and leaving nothing in tmp
extension AppModel {
    /// Photos is asked first, so a refusal wastes no export
    func saveToPhotos(_ card: LyricCard, as format: LyricFormat) async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else { throw LyricExport.denied }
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

    /// Through iOS's share sheet, the card with every line lit as its thumbnail, `closed` once a video's sheet goes
    func share(_ card: LyricCard, as format: LyricFormat, closed: @escaping @MainActor () -> Void) async throws {
        guard let image = LyricExport.image(card) else { throw LyricExport.failed }
        guard format == .video, let clip = card.shared.clip else { return share(image, title: card.shared.title) }
        let url = try await LyricVideo.write(card, clip: clip)
        // The sheet closed as the last frames went in
        guard !Task.isCancelled else {
            LyricVideo.discard(url)
            throw CancellationError()
        }
        share(file: url, preview: image, title: card.shared.title, closed: closed)
    }
}

private enum LyricExport {
    nonisolated static let denied = YTMError(.refused, String(localized: "Lily can't add to Photos. Allow it in Settings."))
    nonisolated static let failed = YTMError(.refused, String(localized: "The image couldn't be made."))

    /// Still, every line lit
    static func image(_ card: LyricCard) -> UIImage? {
        var card = card
        card.time = nil
        return AppModel.render(card)
    }

    /// Off the main actor, as PNG takes a moment and Photos runs the block on its own queue
    @concurrent static func add(image: CGImage) async throws {
        guard let png = UIImage(cgImage: image).pngData() else { throw failed }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: png, options: nil)
        }
    }

    /// Moved in rather than copied
    @concurrent static func add(video url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let options = PHAssetResourceCreationOptions()
            options.shouldMoveFile = true
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: url, options: options)
        }
    }
}
