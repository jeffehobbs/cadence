import Foundation

/// How an estimated heart rate becomes a musical tempo.
///
/// The default is the literal one — the music beats at your pulse — because that
/// is the idea worth having. What the mapping adds is the two things that make
/// the literal version musical: a range to fold into, so a resting 52 becomes a
/// perfectly good 104 rather than a dirge, and a slew limit, so a tempo that has
/// somewhere to go gets there over a minute instead of lurching.
public struct TempoMapping: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable {
        /// Tempo *is* the heart rate, times `ratio`.
        case direct
        /// Heart rate from resting to resting + `span` is stretched across
        /// `lowTempo` … `highTempo`. For apps that want the body's shape without
        /// its absolute numbers.
        case banded
    }

    public var mode: Mode = .direct
    public var ratio: Double = 1
    public var lowTempo: Double = 70
    public var highTempo: Double = 140
    public var span: Double = 55
    /// The window the result is folded into by doubling or halving. A pulse of
    /// 52 is not a tempo anyone wants; 104 is the same pulse.
    public var foldLow: Double = 62
    public var foldHigh: Double = 148
    /// Maximum change in beats per minute per minute. Tempo is the most audible
    /// thing in the app, so it moves at the speed of a mood rather than a
    /// sensor reading.
    public var slewPerMinute: Double = 8
    /// The listener's own correction, in beats per minute, from the tuning
    /// screen. Applied to the *heart rate* rather than the tempo, so it means
    /// "the estimate runs high/low" rather than "make the music faster".
    public var trim: Double = 0

    public init() {}

    public func tempo(forHeartRate heartRate: Double, resting: Double) -> Double {
        var tempo: Double
        switch mode {
        case .direct:
            tempo = heartRate * ratio
        case .banded:
            let position = min(1, max(0, (heartRate - resting) / max(1, span)))
            tempo = lowTempo + (highTempo - lowTempo) * position
        }
        // Fold rather than clamp: halving or doubling keeps the relationship to
        // the pulse exact, where clamping would quietly stop tracking it.
        var guardCount = 0
        while tempo < foldLow && guardCount < 4 { tempo *= 2; guardCount += 1 }
        while tempo > foldHigh && guardCount < 8 { tempo /= 2; guardCount += 1 }
        return min(240, max(30, tempo))
    }

    /// One step of the slew limiter.
    public func approach(_ current: Double, toward target: Double, over seconds: Double) -> Double {
        guard current > 0 else { return target }
        let limit = slewPerMinute * seconds / 60
        return current + min(limit, max(-limit, target - current))
    }
}
