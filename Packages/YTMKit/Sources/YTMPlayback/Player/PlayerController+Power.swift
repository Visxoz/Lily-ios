import Foundation
import YTMCore

/// Low Power Mode or a hot phone rests moving covers, warm-ups and read-ahead
extension PlayerController {
    /// The moving art setting in force, off while saving power
    public var animatedArt: AnimatedArt { savingPower ? .off : settings.value.animatedArt }

    /// Reads both now and again as either changes
    func followPower() {
        readPower()
        let names = [Notification.Name.NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification]
        listening += names.map { name in
            Task { [weak self] in
                for await _ in NotificationCenter.default.notifications(named: name) { self?.readPower() }
            }
        }
    }

    func powerChanged() {
        if let current { nowPlaying?.showMotion(of: current, animatedArt, fetching: !isStopped) }
        stopFetchingAheadIfBarred()
    }

    /// Set only on a change, as views observe it and heat steps often
    private func readPower() {
        let info = ProcessInfo.processInfo
        let saving = info.isLowPowerModeEnabled || [.serious, .critical].contains(info.thermalState)
        if saving != savingPower { savingPower = saving }
    }
}
