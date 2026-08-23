import Foundation

/// Where a heart-rate measurement came from.
public enum ObservationOrigin: String, Codable, Sendable {
    /// A real sample from HealthKit — a watch, a chest strap, a manual entry.
    case health
    /// The listener tapped along with their own pulse in the tuning screen.
    case tap
    /// Typed in.
    case manual

    public var label: String {
        switch self {
        case .health: return "Health"
        case .tap:    return "Pulse tap"
        case .manual: return "Entered"
        }
    }
}

/// One measured heart rate, and what the phone could see at that moment.
public struct CadenceObservation: Codable, Identifiable, Sendable {
    public var id = UUID()
    public var date: Date
    public var features: CadenceFeatures
    public var heartRate: Double
    public var origin: ObservationOrigin
    /// What the model predicted immediately *before* this measurement was
    /// learned from. Recording it here is what makes the error figure on the
    /// tuning screen an honest one: it is a prediction the model made without
    /// having seen the answer, not the residual of a fit that already includes it.
    public var predicted: Double?

    public init(date: Date = Date(), features: CadenceFeatures, heartRate: Double,
                origin: ObservationOrigin, predicted: Double? = nil) {
        self.date = date
        self.features = features
        self.heartRate = heartRate
        self.origin = origin
        self.predicted = predicted
    }
}

/// The heart-rate model: a small linear fit of *elevation above resting*.
///
/// Predicting elevation rather than absolute heart rate is the decision that
/// makes one set of starting weights work for anybody. A resting rate of 48 and
/// a resting rate of 74 are different people; what walking upstairs adds to each
/// of them is much more alike. HealthKit supplies the baseline, and everything
/// here is the distance above it.
///
/// The fit is ridge regression **toward the priors rather than toward zero**.
/// With no observations the model is exactly the shipped prior; with a few it
/// moves a little; with hundreds it is mostly the listener's own data. A plain
/// ridge would shrink an untrained model toward "no elevation ever", which is
/// worse than the guess it started with — and that is the trap in every
/// "learns about you" feature that starts out empty.
public struct CadenceModel: Codable, Equatable, Sendable {
    public var weights: [Double]

    /// Starting weights, in beats per minute above resting.
    public static let prior: [Double] = [
        6,     // bias — awake, upright, not asleep
        8,     // steps per second
        4,     // steps per second, squared: effort is not linear in pace
        4,     // walking
        12,    // running
        26,    // cycling — legs work hard while the phone barely moves
        1,     // in a vehicle
        7,     // broadband movement
        5,     // floors per minute
        3.5,   // active kcal per minute
        -2,    // circadian
        -3,
    ]

    /// How hard each prior resists being moved, in units of "equivalent
    /// observations". The terms that are rarely observed on a phone in a pocket
    /// — cycling, climbing, the circadian shape — are stiffer, because a dozen
    /// samples of a bike ride should nudge them rather than redefine them.
    static let stiffness: [Double] = [30, 20, 20, 25, 25, 40, 40, 25, 40, 30, 40, 40]

    /// Older evidence counts for less. Fitness, medication and life change; a
    /// year-old bike ride should not outvote last week's.
    static let halfLifeDays = 30.0

    public init(weights: [Double] = CadenceModel.prior) {
        self.weights = weights.count == CadenceFeatures.dimension ? weights : CadenceModel.prior
    }

    /// Beats per minute above resting.
    public func elevation(for features: CadenceFeatures) -> Double {
        zip(weights, features.design).reduce(0) { $0 + $1.0 * $1.1 }
    }

    /// The predicted heart rate. Clamped to what a heart actually does, so a
    /// wild feature reading cannot produce a wild tempo.
    public func predict(_ features: CadenceFeatures) -> Double {
        let hr = features.restingHeartRate + elevation(for: features)
        return min(205, max(35, hr))
    }

    /// Refit from scratch. Cheap enough to do on every new observation: twelve
    /// unknowns and a few thousand rows is microseconds, and refitting rather
    /// than updating means changing a prior or dropping an observation cannot
    /// leave stale evidence baked into the weights.
    public static func fitted(to observations: [CadenceObservation],
                              now: Date = Date()) -> CadenceModel {
        let n = CadenceFeatures.dimension
        // Normal equations, seeded with the prior: (λ + XᵀWX) w = λ·w_prior + XᵀWy
        var a = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        var b = [Double](repeating: 0, count: n)
        for i in 0..<n {
            a[i][i] = stiffness[i]
            b[i] = stiffness[i] * prior[i]
        }

        for observation in observations {
            let ageDays = max(0, now.timeIntervalSince(observation.date) / 86_400)
            let weight = pow(0.5, ageDays / halfLifeDays)
            guard weight > 0.01 else { continue }
            let x = observation.features.design
            let y = observation.heartRate - observation.features.restingHeartRate
            for i in 0..<n {
                let wx = weight * x[i]
                guard wx != 0 else { continue }
                for j in 0..<n { a[i][j] += wx * x[j] }
                b[i] += wx * y
            }
        }

        return CadenceModel(weights: solve(a, b) ?? prior)
    }

    /// Gaussian elimination with partial pivoting. Twelve by twelve; there is no
    /// case for a linear-algebra dependency here.
    static func solve(_ matrix: [[Double]], _ rhs: [Double]) -> [Double]? {
        var a = matrix
        var b = rhs
        let n = b.count
        for col in 0..<n {
            var pivot = col
            for row in (col + 1)..<n where abs(a[row][col]) > abs(a[pivot][col]) { pivot = row }
            guard abs(a[pivot][col]) > 1e-9 else { return nil }
            if pivot != col { a.swapAt(pivot, col); b.swapAt(pivot, col) }
            let d = a[col][col]
            for row in (col + 1)..<n {
                let factor = a[row][col] / d
                guard factor != 0 else { continue }
                for k in col..<n { a[row][k] -= factor * a[col][k] }
                b[row] -= factor * b[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for row in stride(from: n - 1, through: 0, by: -1) {
            var sum = b[row]
            for k in (row + 1)..<n { sum -= a[row][k] * x[k] }
            x[row] = sum / a[row][row]
            guard x[row].isFinite else { return nil }
        }
        return x
    }
}

/// How well the tuning is going, for the screen that shows it.
public struct Calibration: Codable, Equatable, Sendable {
    public var observations: Int = 0
    /// Mean absolute error in beats per minute, over predictions the model made
    /// *before* it saw the answer. Nil until there are a few.
    public var meanError: Double?
    /// The same, over the twenty most recent observations.
    public var recentError: Double?
    public var lastObservation: Date?
    /// Which activities have been seen, so the screen can say what is missing —
    /// a model tuned only while sitting still has nothing to say about a walk.
    public var coverage: [ActivityClass: Int] = [:]

    /// 0 … 1. Rises with evidence and falls with error; deliberately slow to
    /// reach the top, because the honest answer early on is "not very".
    public var confidence: Double {
        let evidence = min(1, Double(observations) / 60)
        let accuracy: Double
        if let error = recentError ?? meanError {
            accuracy = max(0, 1 - error / 25)
        } else {
            accuracy = 0.35
        }
        let breadth = min(1, Double(coverage.values.filter { $0 >= 3 }.count) / 3)
        return min(1, 0.15 + 0.45 * evidence + 0.25 * accuracy + 0.15 * breadth)
    }

    public static func measured(from observations: [CadenceObservation]) -> Calibration {
        var result = Calibration()
        result.observations = observations.count
        result.lastObservation = observations.last?.date
        for observation in observations {
            result.coverage[observation.features.activity, default: 0] += 1
        }
        let errors = observations.compactMap { observation -> Double? in
            guard let predicted = observation.predicted else { return nil }
            return abs(predicted - observation.heartRate)
        }
        if errors.count >= 3 {
            result.meanError = errors.reduce(0, +) / Double(errors.count)
            let recent = errors.suffix(20)
            result.recentError = recent.reduce(0, +) / Double(recent.count)
        }
        return result
    }
}
