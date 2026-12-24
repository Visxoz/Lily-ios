import Foundation
import YTMCore
#if os(iOS)
import UIKit
#endif

/// Low Power Mode, a hot phone or Reduce Motion rests moving covers, warm-ups and speculative prefetch
extension PlayerController {
    /// The moving art setting in force, off while saving power or with Reduce Motion enabled
    public var animatedArt: AnimatedArt { savingPower || reduceMotion ? .off : settings.value.animatedArt }

    /// Reads power, thermal and Reduce Motion state now and again as any changes
    func followPower() {
        readPower()
        readReduceMotion()
        let powerNames = [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification]
        listening += powerNames.map { name in
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: name) { self?.readPower() }
            }
        }
        #if os(iOS)
        listening.append(Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: UIAccessibility.reduceMotionStatusDidChangeNotification) {
                self?.readReduceMotion()
            }
        })
        #endif
    }

    /// `lifted` when Low Power Mode or the heat ends, which arms the next-track prefetch it cancelled
    func powerChanged(lifted: Bool = false) {
        if let current, !isPlayingStorySoundtrack { nowPlaying?.showMotion(of: current, animatedArt, fetching: !isStopped) }
        followPrefetchPolicy()
        if lifted, !downloads.constrained {
            prefetchNext()
        } else if !savingPower {
            prefetchSung()
        }
    }

    /// Set only on a change, as views observe it and heat steps often
    private func readPower() {
        let info = ProcessInfo.processInfo
        let saving = info.isLowPowerModeEnabled || [.serious, .critical].contains(info.thermalState)
        if saving != savingPower { savingPower = saving }
    }

    private func readReduceMotion() {
        #if os(iOS)
        let reduced = UIAccessibility.isReduceMotionEnabled
        #else
        let reduced = false
        #endif
        if reduced != reduceMotion { reduceMotion = reduced }
    }
}
