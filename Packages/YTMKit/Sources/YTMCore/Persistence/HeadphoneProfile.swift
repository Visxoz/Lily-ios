import Foundation

/// AutoEq's correction for one output device
public struct HeadphoneProfile: Codable, Equatable, Sendable {
    /// The audio route's port UID
    public var device: String
    /// The AutoEq model shown
    public var name: String
    /// Per equaliser band in dB
    public var gains: [Float]
    public var on: Bool

    public init(device: String, name: String, gains: [Float], on: Bool = true) {
        self.device = device
        self.name = name
        self.gains = gains
        self.on = on
    }
}

extension Settings {
    /// One per device, the oldest dropped past it
    static let maxHeadphoneProfiles = 20

    public func headphoneProfile(for device: String?) -> HeadphoneProfile? {
        headphoneProfiles.first { $0.device == device }
    }

    /// Replaces the device's, as newest
    public mutating func saveHeadphoneProfile(_ profile: HeadphoneProfile) {
        headphoneProfiles.removeAll { $0.device == profile.device }
        headphoneProfiles.append(profile)
        headphoneProfiles.removeFirst(max(headphoneProfiles.count - Self.maxHeadphoneProfiles, 0))
    }

    public mutating func removeHeadphoneProfile(for device: String) {
        headphoneProfiles.removeAll { $0.device == device }
    }

    /// The user's bands plus the correction while on, left for the unit to clamp
    public func equaliser(on device: String?) -> (enabled: Bool, gains: [Float]) {
        guard let profile = headphoneProfile(for: device), profile.on else { return (equaliserEnabled, equaliserGains) }
        guard equaliserEnabled else { return (true, profile.gains) }
        return (true, zip(profile.gains, equaliserGains).map(+))
    }
}
