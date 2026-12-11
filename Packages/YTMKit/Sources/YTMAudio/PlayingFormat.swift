/// What the engine really plays for an item, for stats for nerds
public struct PlayingFormat: Sendable {
    /// The file's own rate, before any resampling for a blend
    public let sampleRate: Double
    public let channels: Int
    /// Lossless files only
    public let bitDepth: Int?
    /// Opened from the whole copy in the play cache, so nothing streams
    public let fromCopy: Bool
    /// Normalisation's gain on it, nil while normalising is off
    public let gain: Float?
    /// The device's rate, nil if the system hasn't given one
    public let outputRate: Double?
}
