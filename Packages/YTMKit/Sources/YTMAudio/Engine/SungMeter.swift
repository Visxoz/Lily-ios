import AVFoundation
import SoundAnalysis

extension Automix {
    /// Frames from the start of those fed to where singing first starts and last ends
    enum Voice: Codable, Equatable, Sendable {
        case unsung
        case sung(first: Double, last: Double)
    }
}

/// The sound classifier Apple ships, over the frames a scan feeds it, for where they are sung
final class SungMeter: NSObject, SNResultsObserving {
    /// Start, end in frames, and how sure the classifier is of a voice
    typealias Window = (start: Double, end: Double, score: Double)

    /// A window this sure means the frames are sung
    private static let sure = 0.3
    /// Windows this sure bound the singing, a peak under it means none
    private static let likely = 0.15
    /// Speech left out as it fires on instrumentals
    private static let voices = ["singing", "rapping", "choir_singing"]
    private static let capacity = 8_192

    private var analyser: SNAudioStreamAnalyzer?
    private let buffer: AVAudioPCMBuffer
    private let mono: UnsafeMutablePointer<Float>
    private let rate: Double
    private var fed: AVAudioFramePosition = 0
    private(set) var windows: [Window] = []
    private(set) var failed = false

    init?(rate: Double) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(Self.capacity)),
              let mono = buffer.floatChannelData?[0],
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1),
              // A label gone would read every song unsung
              Self.voices.allSatisfy(request.knownClassifications.contains)
        else { return nil }
        request.windowDuration = CMTime(seconds: 1, preferredTimescale: 1_000)
        request.overlapFactor = 0.5
        let analyser = SNAudioStreamAnalyzer(format: format)
        self.analyser = analyser
        self.buffer = buffer
        self.mono = mono
        self.rate = rate
        super.init()
        do { try analyser.add(request, withObserver: self) } catch { return nil }
    }

    func add(_ channels: Crossfade.Channels, count: Int) {
        guard let analyser else { return }
        for start in stride(from: 0, to: count, by: Self.capacity) {
            let run = min(count - start, Self.capacity)
            Crossfade.mono((channels.left + start, channels.right + start), count: run, into: mono)
            buffer.frameLength = AVAudioFrameCount(run)
            analyser.analyze(buffer, atAudioFramePosition: fed)
            fed += AVAudioFramePosition(run)
        }
    }

    /// Feeds pre-mixed mono samples so `Track.Meters` only downmixes each decoded chunk once
    func add(mono source: UnsafePointer<Float>, count: Int) {
        guard let analyser else { return }
        for start in stride(from: 0, to: count, by: Self.capacity) {
            let run = min(count - start, Self.capacity)
            mono.update(from: source + start, count: run)
            buffer.frameLength = AVAudioFrameCount(run)
            analyser.analyze(buffer, atAudioFramePosition: fed)
            fed += AVAudioFramePosition(run)
        }
    }

    /// Nil when unknown, the analyser freed at once
    func voice(within frames: Int) -> Automix.Voice? {
        analyser?.completeAnalysis()
        analyser = nil
        return failed ? nil : Self.voice(windows, frames: frames)
    }

    /// Windows in time order, nil when there are none or they are neither sure nor clear of a voice
    static func voice(_ windows: [Window], frames: Int) -> Automix.Voice? {
        guard frames > 0 else { return nil }
        // Tail scans feed past the sound end, so windows outside the frames kept never count
        let inside = windows.filter { $0.start < Double(frames) && $0.end > 0 }
        guard let peak = inside.lazy.map(\.score).max() else { return nil }
        if peak < likely { return .unsung }
        guard peak >= sure, let first = inside.first(where: { $0.score >= likely }),
              let last = inside.last(where: { $0.score >= likely })
        else { return nil }
        let clip = { (frame: Double) in min(max(frame, 0), Double(frames)) }
        return .sung(first: clip(first.start), last: clip(last.end))
    }

    func request(_ request: any SNRequest, didProduce result: any SNResult) {
        guard let result = result as? SNClassificationResult else { return }
        let score = Self.voices.lazy.compactMap { result.classification(forIdentifier: $0)?.confidence }.max() ?? 0
        windows.append((result.timeRange.start.seconds * rate, result.timeRange.end.seconds * rate, score))
    }

    func request(_ request: any SNRequest, didFailWithError error: any Error) {
        failed = true
    }
}
