import AVFoundation
import os
import Synchronization
#if os(iOS)
import UIKit
#endif

/// Unplugging the device playing pauses, unless Settings says to carry on, a device plugged in plays on and the
/// engine follows the new output itself.
@MainActor final class AudioSessionController {
    #if os(iOS)
    /// Serialises session calls off the main actor so mediaserverd IPC never stalls a tap
    private nonisolated static let queue = DispatchQueue(label: "Lily.audioSession", qos: .userInitiated)
    private var isActive = false
    /// Set on init, services reset, deactivation, pause and stop so active track starts skip redundant route IPC
    private var needsRouteRefresh = true
    /// In-flight activation, so back-to-back calls join it rather than racing
    private var activating: Task<Bool, Never>?
    /// Route generation of an in-flight reread, so rapid skips coalesce into one IPC call
    private var rereadingRoute: UInt64?
    /// Bumped on activation, deactivation or reset, locked so work on the queue can bail early
    private nonisolated let generationState = Mutex<UInt64>(0)
    /// Bumped on route changes and resets so a slow activation never overwrites a newer route
    private var routeGeneration: UInt64 = 0
    /// Bumped on KVO volume updates and route changes so a slow off-main read never overwrites a newer level
    private var volumeGeneration: UInt64 = 0
    /// Playing when the system took the session away, so it resumes only then.
    private(set) var resumesAfterInterruption = false
    /// iOS said to resume, waiting for the route to settle
    private var resumeRecommended = false
    private var settling: Task<Void, Never>?
    /// Background time held while that resume waits
    private var awake = UIBackgroundTaskIdentifier.invalid
    private static let settleTime = Duration.milliseconds(1500)
    /// iOS's refusals of a session asked for from the background
    private nonisolated static let backgroundRefusals: [AVAudioSession.ErrorCode] = [.cannotInterruptOthers, .cannotStartPlaying]
    private var observers: [NotificationCenter.ObservationToken] = []
    /// The media services reset and route changes have no typed messages, so they are observed by name.
    private var resetObserver: (any NSObjectProtocol)?
    private var routeObserver: (any NSObjectProtocol)?
    /// A route change while suspended may go unreported, so returning to the foreground asks for a fresh read
    private var foregroundObserver: (any NSObjectProtocol)?
    /// iOS 26 has no typed session messages either, so interruptions come by name there.
    private var interruptionObserver: (any NSObjectProtocol)?
    /// Only while Pause at zero volume is on
    private var volumeObservation: NSKeyValueObservation?
    private var volume = VolumeReading(level: 0, route: [])
    /// Set while the microphone has the session, called if a play or a call takes it back
    private var onListeningLost: (@MainActor () -> Void)?

    init(player: PlayerController) {
        let session = AVAudioSession.sharedInstance()
        let center = NotificationCenter.default
        if #available(iOS 27, *) {
            observers = [
                center.addObserver(of: session, for: .didBecomeInactive) { [weak self, weak player] message in
                    // Lily's own after listening is already noted, and would undo a play that followed it
                    guard let self, case .systemInterruption = message.deactivationResult else { return }
                    deactivate()
                    if let player { interrupted(player) }
                },
                center.addObserver(of: session, for: .resumptionRecommendation) { [weak self, weak player] message in
                    guard let self, let player else { return }
                    resume(player, recommended: message.recommendation == .shouldResume)
                },
            ]
        } else {
            interruptionObserver = center.addObserver(
                forName: AVAudioSession.interruptionNotification, object: session, queue: .main
            ) { [weak self, weak player] notification in
                let info = notification.userInfo
                let type = (info?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
                let options = AVAudioSession.InterruptionOptions(rawValue: info?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
                guard let self, let player else { return }
                MainActor.assumeIsolated {
                    switch type {
                    case .began:
                        deactivate()
                        interrupted(player)
                    case .ended:
                        resume(player, recommended: options.contains(.shouldResume))
                    default:
                        break
                    }
                }
            }
        }
        resetObserver = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main
        ) { [weak self, weak player] _ in
            guard let self, let player else { return }
            MainActor.assumeIsolated { self.servicesReset(player) }
        }
        routeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: session, queue: .main
        ) { [weak self, weak player] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt)
                .flatMap(AVAudioSession.RouteChangeReason.init)
            guard let self, let player else { return }
            MainActor.assumeIsolated {
                self.routeGeneration += 1
                self.volumeGeneration &+= 1
                self.needsRouteRefresh = false
                let session = AVAudioSession.sharedInstance()
                let outputs = session.currentRoute.outputs
                if self.volumeObservation != nil {
                    self.volume = VolumeReading(level: session.outputVolume, route: outputs.map(\.uid))
                }
                player.outputChanged(to: Self.output(from: outputs))
                // Apple's reason for headphones unplugged or Bluetooth, AirPlay, CarPlay or USB going away
                let unplugged = reason == .oldDeviceUnavailable
                // Whatever the setting, a dropped song never carries on through the speaker
                if unplugged { player.forgetCarryOn() }
                guard unplugged, player.settings.value.pauseOnUnplug else {
                    // The route moved, so a resume waits for it afresh
                    if self.resumeRecommended { self.resumeWhenSettled(player) }
                    return
                }
                // A call ending after the headphones were pulled must not resume through the speaker.
                self.forgetResume()
                player.outputUnplugged()
            }
        }
        foregroundObserver = center.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self, weak player] _ in
            guard let self, let player else { return }
            MainActor.assumeIsolated { self.rereadOutput(player) }
        }
        rereadOutput(player)
    }

    isolated deinit {
        settling?.cancel()
        activating?.cancel()
        endBackgroundTime()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for observer in [resetObserver, routeObserver, foregroundObserver, interruptionObserver].compactMap(\.self) {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Forces the next activation to re-read the output route so background resumes after suspension refresh EQ
    func markRouteStale() {
        needsRouteRefresh = true
    }

    /// Wakes the session in the background, returning nil when it's already active
    @discardableResult
    func activate(player: PlayerController) -> Task<Bool, Never>? {
        loseListening()
        if isActive {
            if needsRouteRefresh { rereadOutput(player) }
            return nil
        }
        if let activating { return activating }
        needsRouteRefresh = false
        let generation = bumpGeneration()
        let route = routeGeneration
        let volGen = volumeGeneration
        let wantVolume = volumeObservation != nil
        let task = Task<Bool, Never> { [weak self, weak player] in
            let outcome = await withCheckedContinuation { (continuation: CheckedContinuation<(active: Bool, output: OutputDevice?, volume: VolumeReading?)?, Never>) in
                Self.queue.async { [weak self] in
                    guard let self, self.generationState.withLock({ $0 }) == generation else {
                        continuation.resume(returning: nil)
                        return
                    }
                    let active = Self.activateSession()
                    let session = AVAudioSession.sharedInstance()
                    let outputs = session.currentRoute.outputs
                    let output = Self.output(from: outputs)
                    // iOS may not report the volume while inactive, so read it off-main alongside activation
                    let reading = active && wantVolume ? VolumeReading(level: session.outputVolume, route: outputs.map(\.uid)) : nil
                    continuation.resume(returning: (active, output, reading))
                }
            }
            guard let self, let outcome, generationState.withLock({ $0 }) == generation else { return false }
            activating = nil
            if outcome.active {
                isActive = true
                if let reading = outcome.volume, volumeObservation != nil, routeGeneration == route, volumeGeneration == volGen {
                    volume = reading
                }
            }
            if routeGeneration == route { player?.outputChanged(to: outcome.output) }
            return outcome.active
        }
        activating = task
        return task
    }

    func beginListening(lost: @escaping @MainActor () -> Void) async -> Bool {
        // So the next play sets the session up for playback again
        deactivate()
        onListeningLost = lost
        let active = await withCheckedContinuation { continuation in
            Self.queue.async {
                let session = AVAudioSession.sharedInstance()
                // Other apps play on, as theirs may be the song to hear
                var options: AVAudioSession.CategoryOptions = [.mixWithOthers, .allowBluetoothA2DP, .allowAirPlay]
                // Off the receiver, but only from the speaker, as this would take the sound from headphones
                if session.currentRoute.outputs.contains(where: { $0.portType == .builtInSpeaker }) { options.insert(.defaultToSpeaker) }
                do {
                    try session.setCategory(.playAndRecord, mode: .measurement, options: options)
                    try session.setActive(true)
                    continuation.resume(returning: true)
                } catch {
                    Logger.playback.error("The microphone couldn't have the audio session: \(error.localizedDescription, privacy: .private)")
                    continuation.resume(returning: false)
                }
            }
        }
        guard onListeningLost == nil else { return active }
        // Lost to a call before it was on, so nothing else turns it off, while a play has set up its own
        if active, !isActive, activating == nil { restorePlayback() }
        return false
    }

    func endListening() {
        guard onListeningLost != nil else { return }
        onListeningLost = nil
        restorePlayback()
    }

    private func restorePlayback() {
        Self.queue.async {
            let session = AVAudioSession.sharedInstance()
            // Inactive first, or the change would silence other apps
            try? session.setActive(false)
            try? session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        }
    }

    private func loseListening() {
        let lost = onListeningLost
        onListeningLost = nil
        lost?()
    }

    /// A route change while suspended may go unreported, so the output is read again, off the main actor
    private func rereadOutput(_ player: PlayerController) {
        let route = routeGeneration
        needsRouteRefresh = false
        guard rereadingRoute != route else { return }
        rereadingRoute = route
        Task { [weak self, weak player] in
            let output = await withCheckedContinuation { (continuation: CheckedContinuation<OutputDevice?, Never>) in
                Self.queue.async { continuation.resume(returning: Self.output(from: AVAudioSession.sharedInstance().currentRoute.outputs)) }
            }
            guard let self else { return }
            if rereadingRoute == route { rereadingRoute = nil }
            // `outputChanged` ignores the device already in use
            guard routeGeneration == route else { return }
            player?.outputChanged(to: output)
        }
    }

    private func bumpGeneration() -> UInt64 {
        generationState.withLock {
            $0 += 1
            return $0
        }
    }

    private func deactivate() {
        _ = bumpGeneration()
        activating = nil
        isActive = false
        needsRouteRefresh = true
    }

    private nonisolated static func activateSession() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            // Long-form audio routes as Music does, so AirPods can take the sound over from the car.
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
            try session.setActive(true)
            return true
        } catch {
            Logger.playback.error("The audio session couldn't start: \(error.localizedDescription, privacy: .private)")
            if backgroundRefusals.contains(where: { $0.rawValue == (error as NSError).code }) { return activateMixing() }
            return false
        }
    }

    /// iOS admits a mixing session where it refuses a silencing one, which then takes over
    private nonisolated static func activateMixing() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
            // Only now, so a session left mixing is asked for again by the next play
            return true
        } catch {
            Logger.playback.error("Nor could one that mixes: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    private func interrupted(_ player: PlayerController) {
        loseListening()
        // Taken again, so a resume waits for the next recommendation
        stopWaiting()
        // After the pause, which forgets any resume
        if player.pauseForInterruption() { resumesAfterInterruption = true }
    }

    /// The reset took the session with it, so the next `activate` sets it up again, as Apple asks.
    private func servicesReset(_ player: PlayerController) {
        loseListening()
        deactivate()
        routeGeneration += 1
        volumeGeneration &+= 1
        forgetResume()
        player.mediaServicesReset()
        rereadOutput(player)
    }

    private func resume(_ player: PlayerController, recommended: Bool) {
        guard recommended, resumesAfterInterruption else { return forgetResume() }
        resumeRecommended = true
        if awake == .invalid {
            // Out of time, the wait stops but the resume is kept
            awake = UIApplication.shared.beginBackgroundTask(withName: "Resume") { [weak self] in
                self?.stopWaiting()
                self?.endBackgroundTime()
            }
        }
        resumeWhenSettled(player)
    }

    private var onCall: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains {
            $0.portType == .bluetoothHFP || $0.portType == .builtInReceiver
        }
    }

    /// A resume fails while a hanging-up app holds the output, so the route settles first
    private func resumeWhenSettled(_ player: PlayerController) {
        settling?.cancel()
        settling = nil
        guard !onCall else { return }
        let due = ContinuousClock.now + Self.settleTime
        settling = Task { [weak self, weak player] in
            try? await Task.sleep(until: due)
            guard let self, let player, !Task.isCancelled, resumesAfterInterruption else { return }
            guard !due.overslept else { return forgetResume() }
            // Back on a call's ports, its route change waits afresh
            guard !onCall else { return }
            forgetResume()
            player.setPaused(false, user: false)
        }
    }

    func forgetResume() {
        resumesAfterInterruption = false
        stopWaiting()
        endBackgroundTime()
    }

    private func stopWaiting() {
        resumeRecommended = false
        settling?.cancel()
        settling = nil
    }

    private func endBackgroundTime() {
        guard awake != .invalid else { return }
        UIApplication.shared.endBackgroundTask(awake)
        awake = .invalid
    }

    func watchVolume(_ on: Bool, player: PlayerController) {
        volumeObservation = nil
        guard on else { return }
        // Sendable, as the session reports from a thread of its own
        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume) { @Sendable [weak self, weak player] session, _ in
            let level = session.outputVolume
            let route = session.currentRoute.outputs.map(\.uid)
            Task { @MainActor in
                guard let self, let player else { return }
                self.volumeGeneration &+= 1
                let new = VolumeReading(level: level, route: route)
                if self.volume.turnedDown(to: new) { player.volumeTurnedDown() }
                self.volume = new
            }
        }
        readVolumeOffMain()
    }

    private func readVolumeOffMain() {
        let route = routeGeneration
        let volGen = volumeGeneration
        Task { [weak self] in
            let reading = await withCheckedContinuation { (continuation: CheckedContinuation<VolumeReading, Never>) in
                Self.queue.async {
                    let session = AVAudioSession.sharedInstance()
                    continuation.resume(returning: VolumeReading(level: session.outputVolume, route: session.currentRoute.outputs.map(\.uid)))
                }
            }
            guard let self, volumeObservation != nil, routeGeneration == route, volumeGeneration == volGen else { return }
            volume = reading
        }
    }

    private nonisolated static let wiredPorts: [AVAudioSession.Port] = [.headphones, .usbAudio]
    private nonisolated static let headphonePorts: [AVAudioSession.Port] = wiredPorts + [.bluetoothA2DP, .bluetoothLE]

    /// Headphones take the whole route
    private nonisolated static func output(from outputs: [AVAudioSessionPortDescription]) -> OutputDevice? {
        outputs.first.map {
            OutputDevice(
                uid: $0.uid, name: $0.portName, isHeadphones: headphonePorts.contains($0.portType), isWired: wiredPorts.contains($0.portType)
            )
        }
    }
    #else
    init(player _: PlayerController) {}

    func markRouteStale() {}

    @discardableResult
    func activate(player _: PlayerController) -> Task<Bool, Never>? { nil }

    func beginListening(lost _: @escaping @MainActor () -> Void) async -> Bool { false }

    func endListening() {}

    func forgetResume() {}

    var resumesAfterInterruption: Bool { false }

    func watchVolume(_: Bool, player _: PlayerController) {}
    #endif
}

/// Known by its port's UID, which a Bluetooth device keeps between connections
public struct OutputDevice: Equatable, Sendable {
    public let uid: String
    public let name: String
    /// Bluetooth ones include car kits and speakers
    public let isHeadphones: Bool
    /// The UID is the socket's, shared by every pair plugged in
    public let isWired: Bool
}

/// Read with its outputs, so a new output's volume is never taken for a turn down
struct VolumeReading {
    let level: Float
    let route: [String]

    /// Only a change, so a volume already at zero on play is left alone
    func turnedDown(to new: VolumeReading) -> Bool {
        new.level == 0 && level > 0 && new.route == route
    }
}
