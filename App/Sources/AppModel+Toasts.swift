import SwiftUI
import YTMCore

extension AppModel {
    /// Runs an action from outside the screens, a refusal shown as a toast
    func performShowingRefusal(_ action: AppAction) async {
        if let refusal = await perform(action) { showToast(refusal) }
    }

    func showToast(_ message: LocalizedStringResource, undo: (() -> Void)? = nil) {
        toast = Toast(id: (toast?.id ?? 0) + 1, message: String(localized: message), undo: undo)
        toastEdit = nil
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: Self.toastFor)
            guard !Task.isCancelled else { return }
            toast = nil
        }
    }

    /// A sheet's load, a failure toasted and the sheet closed, quiet when closed while loading
    func loadOrDismiss(_ dismiss: DismissAction, failure: (String) -> LocalizedStringResource, _ work: @MainActor () async throws -> Void) async {
        do {
            try await work()
        } catch where !Task.isCancelled {
            showToast(failure(sentence(for: error)))
            dismiss()
        } catch {}
    }

    func closeToast(undoing: Bool) {
        guard let shown = toast, let undo = shown.undo else { return }
        if undoing { undo() }
        // Unless the undo toasted why it couldn't
        if toast == shown { toast = nil }
    }
}
