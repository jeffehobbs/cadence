import Foundation

/// Tap along with your own pulse.
///
/// The one measurement everybody can make without a watch, and the reason the
/// tuning screen works on a phone alone: fifteen seconds of tapping is a real
/// heart rate, and a real heart rate is a training observation. The median of
/// the intervals rather than the mean, because a tap that lands late produces
/// one long gap and one short one, and the mean keeps both.
public struct PulseTap: Sendable {
    private var times: [TimeInterval] = []
    /// Taps further apart than this start a fresh measurement.
    public var resetGap: TimeInterval = 3
    /// How many taps before the reading is worth trusting.
    public var minimumTaps = 6

    public init() {}

    public var count: Int { times.count }
    public var isReady: Bool { times.count > minimumTaps }

    /// Register a tap. Returns the current estimate once there are enough.
    @discardableResult
    public mutating func tap(at now: TimeInterval = Date().timeIntervalSinceReferenceDate) -> Double? {
        if let last = times.last, now - last > resetGap { times.removeAll() }
        times.append(now)
        if times.count > 25 { times.removeFirst(times.count - 25) }
        return estimate
    }

    public var estimate: Double? {
        guard times.count > minimumTaps else { return nil }
        var intervals: [Double] = []
        for i in 1..<times.count { intervals.append(times[i] - times[i - 1]) }
        intervals.sort()
        let median = intervals[intervals.count / 2]
        guard median > 0.25, median < 2.4 else { return nil }   // 25 … 240 bpm
        return 60 / median
    }

    public mutating func reset() { times.removeAll() }
}
