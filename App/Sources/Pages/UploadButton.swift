import SwiftUI
import UniformTypeIdentifiers
import YTMCore

/// The upload pages' Upload, or the pick on its way with Cancel
struct UploadButton: View {
    @Environment(AppModel.self) private var app
    @State private var picking = false

    private static let types = YTMusic.uploadTypes.compactMap { UTType(filenameExtension: $0) }

    var body: some View {
        if let batch = app.uploading {
            HStack(spacing: 8) {
                UploadRing(batch: batch)
                Button("Cancel") { app.cancelUpload() }
            }
        } else {
            Button { picking = true } label: { Image(icon: .add) }
                .accessibilityLabel("Upload songs")
                .fileImporter(isPresented: $picking, allowedContentTypes: Self.types, allowsMultipleSelection: true) { result in
                    switch result {
                    case .success(let urls): app.upload(urls)
                    case .failure(let error): app.showToast("\(sentence(for: error))")
                    }
                }
        }
    }
}

/// Its own view, so progress redraws the ring alone
private struct UploadRing: View {
    let batch: UploadBatch

    var body: some View {
        ProgressRing(fraction: batch.sent, size: 20, label: Text("Uploading \(batch.at + 1) of \(batch.count)"))
            .accessibilityValue(Text(batch.sent, format: .percent.precision(.fractionLength(0)).rounded(rule: .down)))
    }
}
