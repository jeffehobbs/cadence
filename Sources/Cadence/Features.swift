import Foundation

/// What the body is doing, as far as the phone can tell.
public enum ActivityClass: String, Codable, CaseIterable, Sendable {
    case unknown, stationary, walking, running, cycling, automotive

    /// A readable name for the tuning screen.
    public var label: String {
        switch self {
        case .unknown:    return "Unknown"
        case .stationary: return "Still"
        case .walking:    return "Walking"
        case .running:    return "Running"
        case .cycling:    return "Cycling"
        case .automotive: return "In a vehicle"
        }
    }
}

/// One moment's worth of everything Cadence is allowed to know.
///
/// Deliberately small, and deliberately *not* raw sensor data: these are the
/// quantities that plausibly move a heart rate, at a resolution a phone can
/// actually supply. Everything here comes from APIs the user has granted —
/// CoreMotion for movement, HealthKit for the physiological baseline — and none
/// of it leaves the device.
public struct CadenceFeatures: Codable, Equatable, Sendable {
    /// Steps per minute. Zero when still; roughly 100–125 walking, 150–190 running.
    public var stepCadence: Double = 0
    /// Broadband movement energy: RMS acceleration above gravity, in g.
    public var motionEnergy: Double = 0
    public var activity: ActivityClass = .unknown
    /// Floors climbed per minute, from the barometer.
    public var ascentRate: Double = 0
    /// Active energy in kilocalories per minute, averaged over the last few
    /// minutes. The best single proxy for effort when it is available.
    public var effort: Double = 0
    /// Fraction of the day, 0 at midnight … 1 at the next midnight. Heart rate
    /// has a circadian shape whether or not the person is doing anything.
    public var timeOfDay: Double = 0.5
    /// The person's resting heart rate, from HealthKit when it is known.
    /// Everything else in the model is expressed as *elevation above* this,
    /// which is what lets one set of prior weights fit a lot of different people.
    public var restingHeartRate: Double = 62

    public init() {}

    public init(stepCadence: Double = 0, motionEnergy: Double = 0,
                activity: ActivityClass = .unknown, ascentRate: Double = 0,
                effort: Double = 0, timeOfDay: Double = 0.5,
                restingHeartRate: Double = 62) {
        self.stepCadence = stepCadence
        self.motionEnergy = motionEnergy
        self.activity = activity
        self.ascentRate = ascentRate
        self.effort = effort
        self.timeOfDay = timeOfDay
        self.restingHeartRate = restingHeartRate
    }

    /// The design vector the model is linear in.
    ///
    /// Step *rate* rather than cadence, because per-second numbers keep every
    /// coefficient in the same order of magnitude, and a squared term because
    /// the cost of moving is not linear in how fast you are moving — the
    /// difference between 150 and 180 steps a minute is worth far more beats
    /// than the difference between 60 and 90.
    var design: [Double] {
        let rate = stepCadence / 60
        let sin = Foundation.sin(2 * .pi * timeOfDay)
        let cos = Foundation.cos(2 * .pi * timeOfDay)
        return [
            1,                                        // bias: awake and upright
            rate,
            rate * rate,
            activity == .walking ? 1 : 0,
            activity == .running ? 1 : 0,
            activity == .cycling ? 1 : 0,
            activity == .automotive ? 1 : 0,
            min(2.5, motionEnergy),
            min(12, ascentRate),
            min(20, effort),
            sin,
            cos,
        ]
    }

    static let dimension = 12

    static let termNames = [
        "bias", "step rate", "step rate²", "walking", "running", "cycling",
        "in a vehicle", "movement", "climbing", "effort", "circadian sin",
        "circadian cos",
    ]
}
