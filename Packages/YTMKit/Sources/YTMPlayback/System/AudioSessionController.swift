import AVFoundation
import os
#if os(iOS)
import UIKit
#endif

/// Unplugging the device playing pauses, unless Settings says to carry on; a device plugged in plays on, and the
/// engine follows the new output itself.
@MainActor final class AudioSessionController {
    #if os(iOS)
    /// iOS may not report the volume while the session is inactive, so it's read afresh as the session starts
    private var isActive = false {
        didSet { if isActive { readVolume() } }
    }
    /// Playing when the system took the session away, so it resumes only then.
    private var resumeAfterInterruption = false
    /// iOS has said to resume; the wait for the route to settle.
    private var resumeRecommended = false
    private var settling: Task<Void, Never>?
    /// Background time held while that resume waits.
    private var awake = UIBackgroundTaskIdentifier.invalid
    private static let settleTime = Duration.milliseconds(1500)
    /// iOS's refusals of a session asked for from the background.
    private static let backgroundRefusals: [AVAudioSession.ErrorCode] = [.cannotInterruptOthers, .cannotStartPlaying]
    private var observers: [NotificationCenter.ObservationToken] = []
    /// The media services reset and route changes have no typed messages, so they are observed by name.
    private var resetObserver: (any NSObjectProtocol)?
    private var routeObserver: (any NSObjectProtocol)?
    /// iOS 26 has no typed session messages either, so interruptions come by name there.
    private var interruptionObserver: (any NSObjectProtocol)?
    /// Only while Pause at zero volume is on
    private var volumeObservation: NSKeyValueObservation?
    private var volume = VolumeReading(level: 0, route: [])

    init(player: PlayerController) {
        let session = AVAudioSession.sharedInstance()
        let center = NotificationCenter.default
        if #available(iOS 27, *) {
            observers = [
                center.addObserver(of: session, for: .didBecomeInactive) { [weak self, weak player] message in
                    guard let self else { return }
                    // However the system took the session, the next play must ask for it again; only an
                    // interruption pauses the player.
                    isActive = false
                    guard let player, case .systemInterruption = message.deactivationResult else { return }
                    interrupted(player)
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
                        isActive = false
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
                self.readVolume()
                player.outputChanged(to: Self.output())
                // Apple's reason for headphones unplugged and Bluetooth, AirPlay, CarPlay or USB going away.
                let unplugged = reason == .oldDeviceUnavailable
                // Whatever the setting, a song dropped then never carries on through the speaker
                if unplugged { player.forgetCarryOn() }
                guard unplugged, player.settings.value.pauseOnUnplug else {
                    // The route moved, so a resume waits for it afresh.
                    if self.resumeRecommended { self.resumeWhenSettled(player) }
                    return
                }
                // A call ending after the headphones were pulled must not resume through the speaker.
                self.forgetResume()
                player.outputUnplugged()
            }
        }
        player.outputChanged(to: Self.output())
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for observer in [resetObserver, routeObserver, interruptionObserver].compactMap(\.self) {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// Must run before the engine plays; a no-op once active, until the system takes the session away.
    func activate(player: PlayerController) {
        // A route change while suspended may go unreported
        defer { player.outputChanged(to: Self.output()) }
        guard !isActive else { return }
        do {
            // Long-form audio routes as Music does, so AirPods can take the sound over from the car.
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, policy: .longFormAudio)
            try AVAudioSession.sharedInstance().setActive(true)
            isActive = true
        } catch {
            Logger.playback.error("The audio session couldn't start: \(error.localizedDescription, privacy: .public)")
            if Self.backgroundRefusals.contains(where: { $0.rawValue == (error as NSError).code }) { activateMixing() }
        }
    }

    /// A session that mixes is let in where iOS refuses one that silences others; once in, it takes over.
    private func activateMixing() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, options: .mixWithOthers)
            try session.setActive(true)
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
            // Only now, so a session left mixing is asked for again by the next play.
            isActive = true
        } catch {
            Logger.playback.error("Nor could one that mixes: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func interrupted(_ player: PlayerController) {
        // Taken again, so a resume waits for the next recommendation.
        stopWaiting()
        player.forgetCarryOn()
        // A second notice while paused for the first, as when the phone locks during a call, keeps its resume.
        guard player.isPlaying else { return }
        // After the pause, which forgets any resume.
        player.setPaused(true)
        resumeAfterInterruption = true
    }

    /// The reset took the session with it, so the next `activate` sets it up again, as Apple asks.
    private func servicesReset(_ player: PlayerController) {
        isActive = false
        forgetResume()
        player.mediaServicesReset()
        player.outputChanged(to: Self.output())
    }

    private func resume(_ player: PlayerController, recommended: Bool) {
        guard recommended, resumeAfterInterruption else { return forgetResume() }
        resumeRecommended = true
        if awake == .invalid {
            // Out of time: the wait stops, the resume is kept.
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

    /// A resume fails while an app hanging up still holds the output, so it waits for the route to settle.
    private func resumeWhenSettled(_ player: PlayerController) {
        settling?.cancel()
        settling = nil
        guard !onCall else { return }
        let due = ContinuousClock.now + Self.settleTime
        settling = Task { [weak self, weak player] in
            try? await Task.sleep(until: due)
            guard let self, let player, !Task.isCancelled, resumeAfterInterruption else { return }
            guard !due.overslept else { return forgetResume() }
            // Back on a call's ports; its route change waits afresh.
            guard !onCall else { return }
            forgetResume()
            player.setPaused(false)
        }
    }

    func forgetResume() {
        resumeAfterInterruption = false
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
            Task { @MainActor in
                guard let self, let player else { return }
                let new = VolumeReading(level: level, route: Self.outputs())
                if self.volume.turnedDown(to: new) { player.volumeTurnedDown() }
                self.volume = new
            }
        }
        readVolume()
    }

    private func readVolume() {
        guard volumeObservation != nil else { return }
        volume = VolumeReading(level: AVAudioSession.sharedInstance().outputVolume, route: Self.outputs())
    }

    private static func outputs() -> [String] {
        AVAudioSession.sharedInstance().currentRoute.outputs.map(\.uid)
    }

    private static let wiredPorts: [AVAudioSession.Port] = [.headphones, .usbAudio]
    private static let headphonePorts: [AVAudioSession.Port] = wiredPorts + [.bluetoothA2DP, .bluetoothLE]

    /// Headphones take the whole route
    private static func output() -> OutputDevice? {
        AVAudioSession.sharedInstance().currentRoute.outputs.first.map {
            OutputDevice(
                uid: $0.uid, name: $0.portName, isHeadphones: headphonePorts.contains($0.portType), isWired: wiredPorts.contains($0.portType)
            )
        }
    }
    #else
    init(player _: PlayerController) {}

    func activate(player _: PlayerController) {}

    func forgetResume() {}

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

/// The system volume and the outputs it was read on, so a new output's own volume is never taken for a turn down
struct VolumeReading {
    let level: Float
    let route: [String]

    /// Only a change, so a volume already at zero as play is pressed is left alone
    func turnedDown(to new: VolumeReading) -> Bool {
        new.level == 0 && level > 0 && new.route == route
    }
}
