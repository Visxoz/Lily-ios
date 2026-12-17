import Foundation
import YTMCore

extension PlayerController {
    public func installAutomixModels() {
        guard modelWork == nil, !automixModels.isComplete else { return }
        modelProgress = 0
        modelWork = Task { [weak self] in
            let (progress, sink) = AsyncStream.makeStream(of: Double.self, bufferingPolicy: .bufferingNewest(1))
            async let installing = Self.downloadModels(reporting: sink)
            for await fraction in progress { self?.modelProgress = fraction }
            do {
                try await installing
            } catch {
                if !Task.isCancelled { self?.say(sentence(for: error)) }
            }
            // A cancellation or failure can come after a complete model was saved.
            let installed = await AutomixModels.installed()
            self?.settleModels(installed)
        }
    }

    public func cancelModelInstall() {
        if modelProgress != nil { modelWork?.cancel() }
    }

    public func removeAutomixModels() {
        guard modelWork == nil, !automixModels.isEmpty else { return }
        automixModels = AutomixModels()
        followAutomixModels()
        modelWork = Task { [weak self] in
            do {
                try await AutomixModels.remove()
            } catch {
                self?.say(sentence(for: error))
            }
            let installed = await AutomixModels.installed()
            self?.settleModels(installed)
        }
    }

    func loadAutomixModels() {
        modelWork = Task { [weak self] in
            let installed = await AutomixModels.installed()
            self?.settleModels(installed)
        }
    }

    func followAutomixModels() {
        let models = applied?.automix == true ? automixModels : AutomixModels()
        audio.automixModels = (models.beats, models.events, models.vocals)
    }

    private func settleModels(_ installed: AutomixModels) {
        modelWork = nil
        modelProgress = nil
        automixModels = installed
        followAutomixModels()
    }

    @concurrent
    private static func downloadModels(reporting progress: AsyncStream<Double>.Continuation) async throws {
        defer { progress.finish() }
        try await AutomixModels.install { progress.yield($0) }
    }
}
