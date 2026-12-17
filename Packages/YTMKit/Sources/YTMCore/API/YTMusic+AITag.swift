import Foundation

extension YTMusic {
    /// Whether YouTube labels the song AI, asked in English as the label's text is read and signed out as it's public
    @concurrent
    package func isAITagged(videoId: String) async throws -> Bool {
        let id = try Self.videoId(videoId)
        return try await apiCache.aiTags.value(for: id) {
            let next = try await self.innerTube.post(
                "next", body: ["videoId": id], client: .androidMusic, authenticated: false,
                needsVisitorData: false, retries: 0, fieldMask: FieldMasks.aiTag, locale: .english
            )
            return Renderers.isAITagged(next: next)
        }
    }
}
