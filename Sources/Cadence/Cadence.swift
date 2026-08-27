import Combine
import Foundation

/// Permission state, in the one shape both frameworks can be described by.
public enum CadenceAuthorization: String, Sendable {
    case undetermined, granted, denied, unavailable
}

/// What Cadence currently believes.
public struct CadenceEstimate: Equatable, Sendable {
    public enum Source: String, Sendable {
        /// A real measurement, fresh enough to use as it is.
        case measured
        /// A real measurement, carried forward by how much the model says
        /// things have changed since.
        case extrapolated
        /// No measurement — the model alone.
        case modeled

        public var label: String {
            switch self {
            case .measured:     return "Measured"
            case .extrapolated: return "Extrapolated"
            case .modeled:      return "Estimated"
            }
        }
    }

    public var heartRate: Double = 68
    public var tempo: Double = 68
    public var source: Source = .modeled
    public var confidence: Double = 0.3
    public var features = CadenceFeatures()
    public var date = Date()
}

/// A tempo that follows the listener's pulse.
///
/// The problem this library exists for: a phone on its own cannot measure a
/// heart rate, and most listening happens without a watch on. So Cadence does
/// two things. It uses a real measurement whenever one is available — from
/// HealthKit, or from the listener tapping their own pulse — and the rest of the
/// time it *extrapolates* one from what the phone can see: pace, movement,
/// climbing, effort, time of day, and the listener's own resting rate.
///
/// The extrapolation starts from priors that are true of people in general, and
/// then gets tuned to this person in particular. Every real measurement that
/// arrives is stored with what the phone could see at that moment, and the model
/// is refitted from all of them. Nothing is uploaded, nothing is shared, and the
/// file it keeps is protected while the phone is locked.
@MainActor
public final class Cadence: ObservableObject {
    @Published public private(set) var estimate = CadenceEstimate()
    @Published public private(set) var calibration = Calibration()
    @Published public private(set) var healthAuthorization: CadenceAuthorization = .undetermined
    @Published public private(set) var motionAuthorization: CadenceAuthorization = .undetermined
    @Published public private(set) var isRunning = false

    /// How the estimated heart rate becomes a tempo. Written by the host app's
    /// settings and by the tuning screen; persisted.
    @Published public var mapping = TempoMapping() {
        didSet { if mapping != oldValue { save() } }
    }

    public private(set) var model = CadenceModel()
    public private(set) var observations: [CadenceObservation] = []

    /// How long a real measurement counts as current.
    public var measuredWindow: TimeInterval = 90
    /// How long after that the last measurement keeps contributing, carried
    /// forward by the model's own sense of movement. After this it is the model alone.
    public var extrapolationWindow: TimeInterval = 900
    /// At most one observation this often, so a watch streaming every five
    /// seconds does not fill the store with a thousand copies of one minute.
    public var observationInterval: TimeInterval = 45
    public var maximumObservations = 2_000

    private let store: CadenceStore
    private var tick: Timer?
    private var lastObservationAt: Date?
    private var lastMeasured: (bpm: Double, date: Date, elevation: Double)?
    private var lastUpdate = Date()

    #if os(iOS)
    private let motionSource = MotionSource()
    private let healthSource = HealthSource()
    #endif

    /// - Parameters:
    ///   - name: which tuning file this app uses.
    ///   - group: an App Group identifier to share the *observations* with the
    ///     other apps in it. The mapping stays private to this app — one app
    ///     counting a heartbeat as a bar and another as a quarter note must not
    ///     share a tempo mapping — but what has been learned about the person
    ///     is common to all of them, so a newly installed app knows them on its
    ///     first run. Nil, the default, is the behaviour every existing app
    ///     already has: one file, in this app's own container.
    public init(name: String = "cadence", group: String? = nil) {
        store = CadenceStore(name: name, group: group)
        let state = store.load()
        mapping = state.mapping
        observations = state.observations
        refit()
        estimate.heartRate = features().restingHeartRate + model.elevation(for: features())
        estimate.tempo = mapping.tempo(forHeartRate: estimate.heartRate,
                                       resting: features().restingHeartRate)
    }

    // MARK: - Permissions

    /// Ask for what is needed. Motion prompts on first use of the activity
    /// classifier, so starting is itself the request; HealthKit has to be asked
    /// explicitly and will not say what it granted.
    public func requestAuthorization() async {
        #if os(iOS)
        healthAuthorization = await healthSource.requestAuthorization()
        motionAuthorization = MotionSource.authorization
        #else
        healthAuthorization = .unavailable
        motionAuthorization = .unavailable
        #endif
    }

    /// Re-read what the system says now. Permission can be granted or taken away
    /// in Settings while the app is in the background, and nothing tells an app
    /// that happened.
    public func refreshAuthorizationIfNeeded() {
        #if os(iOS)
        motionAuthorization = MotionSource.authorization
        #endif
    }

    // MARK: - Running

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        #if os(iOS)
        motionSource.start()
        healthSource.onHeartRate = { [weak self] bpm, date in
            self?.received(heartRate: bpm, at: date)
        }
        healthSource.start()
        motionAuthorization = MotionSource.authorization
        #endif
        lastUpdate = Date()
        tick?.invalidate()
        // Five seconds: fast enough that a walk registers within a few steps,
        // slow enough to be invisible on a battery over an evening.
        tick = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.update() }
        }
        update()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        tick?.invalidate()
        tick = nil
        #if os(iOS)
        motionSource.stop()
        healthSource.stop()
        #endif
    }

    // MARK: - The estimate

    /// Everything the phone can see right now.
    public func features() -> CadenceFeatures {
        var f = CadenceFeatures()
        let calendar = Calendar.current
        let now = Date()
        let start = calendar.startOfDay(for: now)
        f.timeOfDay = now.timeIntervalSince(start) / 86_400
        #if os(iOS)
        f.stepCadence = motionSource.stepCadence
        f.motionEnergy = motionSource.motionEnergy
        f.activity = motionSource.activity
        f.ascentRate = motionSource.ascentRate
        f.effort = healthSource.effort
        if let resting = healthSource.restingHeartRate { f.restingHeartRate = resting }
        #endif
        return f
    }

    private func update() {
        let now = Date()
        // Bounded at both ends. The slew limiter is given this as its budget,
        // so a run loop that stalled — the app suspended, the phone asleep,
        // a long main-thread hitch — would otherwise hand it minutes' worth of
        // allowance at once and let the tempo arrive in a single step, which is
        // the one thing the limiter exists to prevent.
        let elapsed = min(15, max(0.5, now.timeIntervalSince(lastUpdate)))
        lastUpdate = now

        let f = features()
        let modeled = model.predict(f)
        var heartRate = modeled
        var source = CadenceEstimate.Source.modeled

        if let last = lastMeasured {
            let age = now.timeIntervalSince(last.date)
            if age <= measuredWindow {
                heartRate = last.bpm
                source = .measured
            } else if age <= extrapolationWindow {
                // Carry the measurement forward by how much the model thinks
                // things have changed since it was taken, fading toward the
                // model as it ages. A five-minute-old resting reading is still
                // the best thing known about this person — unless they have
                // started running, and the delta is exactly what notices that.
                let drift = model.elevation(for: f) - last.elevation
                let carried = last.bpm + drift
                let fade = (age - measuredWindow) / (extrapolationWindow - measuredWindow)
                heartRate = carried * (1 - fade) + modeled * fade
                source = .extrapolated
            }
        }

        heartRate = min(205, max(35, heartRate + mapping.trim))
        let target = mapping.tempo(forHeartRate: heartRate, resting: f.restingHeartRate)
        let tempo = mapping.approach(estimate.tempo, toward: target, over: elapsed)

        estimate = CadenceEstimate(heartRate: heartRate, tempo: tempo, source: source,
                                   confidence: source == .measured ? 1 : calibration.confidence,
                                   features: f, date: now)
    }

    // MARK: - Learning

    /// A measurement arrived from HealthKit.
    private func received(heartRate: Double, at date: Date) {
        // Ignore anything stale enough to be history rather than news.
        guard date.timeIntervalSinceNow > -measuredWindow else { return }
        let f = features()
        lastMeasured = (heartRate, date, model.elevation(for: f))
        learn(heartRate: heartRate, at: date, features: f, origin: .health)
        update()
    }

    /// Record a measurement the app made itself — a pulse tap, or a figure the
    /// listener typed in.
    public func note(heartRate: Double, origin: ObservationOrigin = .tap, at date: Date = Date()) {
        guard heartRate > 25, heartRate < 240 else { return }
        let f = features()
        lastMeasured = (heartRate, date, model.elevation(for: f))
        learn(heartRate: heartRate, at: date, features: f, origin: origin, force: true)
        update()
    }

    /// Store an observation and refit.
    ///
    /// The rate limit is not only about file size. A watch reports every few
    /// seconds while sitting still, so without it the fit would be dominated by
    /// whichever activity the listener happened to do for longest — which is
    /// always sitting still, and is the one case the model least needs help with.
    private func learn(heartRate: Double, at date: Date, features f: CadenceFeatures,
                       origin: ObservationOrigin, force: Bool = false) {
        if !force, let last = lastObservationAt {
            let sameActivity = observations.last?.features.activity == f.activity
            if date.timeIntervalSince(last) < observationInterval && sameActivity { return }
        }
        lastObservationAt = date
        let observation = CadenceObservation(date: date, features: f, heartRate: heartRate,
                                             origin: origin, predicted: model.predict(f))
        observations.append(observation)
        if observations.count > maximumObservations {
            observations.removeFirst(observations.count - maximumObservations)
        }
        refit()
        save()
    }

    private func refit() {
        model = CadenceModel.fitted(to: observations)
        calibration = Calibration.measured(from: observations)
    }

    /// Throw the tuning away and go back to the priors. The mapping — the
    /// listener's own choice of how a pulse becomes a tempo — is kept, because
    /// it is a preference rather than a measurement.
    public func forgetTuning() {
        observations.removeAll()
        lastMeasured = nil
        lastObservationAt = nil
        refit()
        save()
        update()
    }

    /// Remove one observation — the tuning screen's way of saying "that reading
    /// was wrong", which matters when a tap-along went badly.
    public func forget(_ observation: CadenceObservation) {
        observations.removeAll { $0.id == observation.id }
        refit()
        save()
    }

    private func save() {
        var state = CadenceState()
        state.mapping = mapping
        state.observations = observations
        store.save(state)
    }
}
