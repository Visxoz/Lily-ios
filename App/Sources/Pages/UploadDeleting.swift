import SwiftUI
import YTMCore

extension EnvironmentValues {
    /// The uploads page Delete from uploads takes the rows off, nil elsewhere
    @Entry var uploadRows: PageModel?
}

/// A row's Delete from uploads, which the page asks about first
struct DeleteUploadItem: View {
    let track: Track

    @Environment(\.uploadRows) private var model
    @Environment(AppModel.self) private var app

    var body: some View {
        if let model, let entity = track.uploadEntity, !app.libraryEdits.contains(entity) {
            Button("Delete from uploads", role: .destructive) { model.deletingUpload = .song(track) }
        }
    }
}

/// Asks before deleting an upload
struct UploadDialog: ViewModifier {
    let model: PageModel?

    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            .deleteAlert("Delete from uploads", presenting: model?.deletingUpload, naming: title, isPresented: shown) { deletion in
                if let model { app.deleteUpload(deletion, in: model) }
            }
    }

    private var shown: Binding<Bool> {
        Binding(get: { model?.deletingUpload != nil }, set: { if !$0 { model?.deletingUpload = nil } })
    }

    private func title(_ deletion: UploadDeletion) -> String {
        switch deletion {
        case .song(let track): track.title
        case .album: model?.page?.header?.title ?? ""
        }
    }
}
