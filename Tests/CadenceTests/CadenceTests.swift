import XCTest
@testable import Cadence

/// The library's whole claim is that it guesses a heart rate and gets better at
/// it. These tests are that claim, stated so it can fail.
final class CadenceTests: XCTestCase {

    // MARK: - The priors, before anybody has taught it anything

    func testPriorsAreOrdered() {
        let model = CadenceModel()
        let resting = features(activity: .stationary)
        let walking = features(cadence: 108, activity: .walking, energy: 0.35)
        let running = features(cadence: 168, activity: .running, energy: 1.1, effort: 9)

        let atRest = model.predict(resting)
        let onFoot = model.predict(walking)
        let atPace = model.predict(running)

        XCTAssertGreaterThan(atRest, 60, "sitting still should read a little above resting")
        XCTAssertLessThan(atRest, 80)
        XCTAssertGreaterThan(onFoot, atRest + 8, "walking has to register")
        XCTAssertGreaterThan(atPace, onFoot + 25, "running has to register a lot more")
        XCTAssertLessThan(atPace, 200, "and still be a heart rate")
    }

    func testPredictionIsClampedToAHeartRate() {
        let model = CadenceModel()
        var wild = features(cadence: 6_000, activity: .running, energy: 99, effort: 999)
        wild.restingHeartRate = 200
        XCTAssertLessThanOrEqual(model.predict(wild), 205)
        var floor = CadenceFeatures()
        floor.restingHeartRate = 10
        XCTAssertGreaterThanOrEqual(model.predict(floor), 35)
    }

    func testNoObservationsMeansThePrior() {
        let fitted = CadenceModel.fitted(to: [])
        XCTAssertEqual(fitted.weights, CadenceModel.prior)
    }

    // MARK: - Tuning

    /// A synthetic person whose heart behaves unlike the priors: a low resting
    /// rate and a much bigger response to moving. The model should end up closer
    /// to them than it started.
    func testTuningBeatsThePriorOnSomeoneUnusual() {
        let person = Person(resting: 48, walkGain: 34, runGain: 78, bias: 3)
        var trained: [CadenceObservation] = []
        var rng = SeededRandom(seed: 7)

        for i in 0..<220 {
            let f = person.moment(index: i, rng: &rng)
            let hr = person.heartRate(for: f, rng: &rng)
            trained.append(CadenceObservation(date: Date().addingTimeInterval(-Double(i) * 60),
                                              features: f, heartRate: hr, origin: .health))
        }
        let tuned = CadenceModel.fitted(to: trained)
        let prior = CadenceModel()

        var priorError = 0.0
        var tunedError = 0.0
        var checks = 0
        for i in 1_000..<1_100 {
            let f = person.moment(index: i, rng: &rng)
            let truth = person.heartRate(for: f, rng: &rng)
            priorError += abs(prior.predict(f) - truth)
            tunedError += abs(tuned.predict(f) - truth)
            checks += 1
        }
        priorError /= Double(checks)
        tunedError /= Double(checks)

        XCTAssertLessThan(tunedError, priorError * 0.6,
                          "tuning should cut the error a long way, not nudge it")
        XCTAssertLessThan(tunedError, 8, "and land within a few beats")
    }

    func testOldEvidenceCountsForLess() {
        // The same wrong-for-this-person observation, once yesterday and once
        // last year. The stale one should barely move the weights.
        let f = features(cadence: 110, activity: .walking, energy: 0.4)
        let recent = CadenceObservation(date: Date().addingTimeInterval(-86_400),
                                        features: f, heartRate: 150, origin: .health)
        let ancient = CadenceObservation(date: Date().addingTimeInterval(-365 * 86_400),
                                         features: f, heartRate: 150, origin: .health)
        let prior = CadenceModel().predict(f)
        let withRecent = CadenceModel.fitted(to: [recent]).predict(f)
        let withAncient = CadenceModel.fitted(to: [ancient]).predict(f)

        XCTAssertGreaterThan(withRecent - prior, 4, "yesterday should count")
        XCTAssertLessThan(abs(withAncient - prior), 1, "last year should not")
    }

    func testCalibrationReportsHonestOutOfSampleError() {
        var observations: [CadenceObservation] = []
        for i in 0..<10 {
            observations.append(CadenceObservation(
                date: Date().addingTimeInterval(-Double(i) * 300),
                features: features(activity: .stationary),
                heartRate: 70, origin: .health, predicted: 76))
        }
        let calibration = Calibration.measured(from: observations)
        XCTAssertEqual(calibration.observations, 10)
        XCTAssertEqual(calibration.meanError ?? 0, 6, accuracy: 0.001)
        XCTAssertEqual(calibration.coverage[.stationary], 10)
        XCTAssertGreaterThan(calibration.confidence, 0.3)
        XCTAssertLessThanOrEqual(calibration.confidence, 1)
    }

    func testConfidenceStartsLow() {
        XCTAssertLessThan(Calibration().confidence, 0.6,
                          "an untrained model should not claim to know much")
    }

    // MARK: - Tempo

    func testRestingPulseFoldsIntoAMusicalRange() {
        var mapping = TempoMapping()
        XCTAssertEqual(mapping.tempo(forHeartRate: 52, resting: 52), 104, accuracy: 0.001)
        XCTAssertEqual(mapping.tempo(forHeartRate: 96, resting: 60), 96, accuracy: 0.001)
        // A hard effort halves rather than clamping, so the music stays in step.
        XCTAssertEqual(mapping.tempo(forHeartRate: 170, resting: 60), 85, accuracy: 0.001)
        mapping.mode = .banded
        let low = mapping.tempo(forHeartRate: 55, resting: 55)
        let high = mapping.tempo(forHeartRate: 140, resting: 55)
        XCTAssertLessThan(low, high)
        XCTAssertEqual(low, 70, accuracy: 0.001)
        XCTAssertEqual(high, 140, accuracy: 0.001)
    }

    func testTempoMovesAtTheSpeedOfAMood() {
        let mapping = TempoMapping()          // 8 bpm per minute
        let stepped = mapping.approach(90, toward: 140, over: 30)
        XCTAssertEqual(stepped, 94, accuracy: 0.001)
        // And gets there eventually.
        var tempo = 90.0
        for _ in 0..<40 { tempo = mapping.approach(tempo, toward: 140, over: 30) }
        XCTAssertEqual(tempo, 140, accuracy: 0.001)
    }

    // MARK: - Tapping

    func testPulseTapReadsTheMedianInterval() {
        var tapper = PulseTap()
        var t = 0.0
        // 72 bpm, with one badly late tap in the middle — the median should
        // shrug it off where a mean would not.
        for i in 0..<12 {
            t += (i == 6 ? 1.4 : 60.0 / 72)
            tapper.tap(at: t)
        }
        let estimate = try? XCTUnwrap(tapper.estimate)
        XCTAssertEqual(estimate ?? 0, 72, accuracy: 1.5)
    }

    func testPulseTapNeedsEnoughTaps() {
        var tapper = PulseTap()
        tapper.tap(at: 0)
        tapper.tap(at: 0.8)
        XCTAssertNil(tapper.estimate)
    }

    // MARK: - Storage

    func testStateSurvivesARoundTrip() throws {
        let store = CadenceStore(name: "cadence-test-\(UUID().uuidString)")
        defer { store.clear() }
        var state = CadenceState()
        state.mapping.trim = -4
        state.observations = [CadenceObservation(features: features(activity: .walking),
                                                 heartRate: 96, origin: .tap, predicted: 91)]
        store.save(state)
        let loaded = store.load()
        XCTAssertEqual(loaded.mapping.trim, -4)
        XCTAssertEqual(loaded.observations.count, 1)
        XCTAssertEqual(loaded.observations.first?.heartRate, 96)
        XCTAssertEqual(loaded.observations.first?.predicted, 91)
    }

    // MARK: - Helpers

    private func features(cadence: Double = 0, activity: ActivityClass = .stationary,
                          energy: Double = 0, effort: Double = 0,
                          resting: Double = 62) -> CadenceFeatures {
        CadenceFeatures(stepCadence: cadence, motionEnergy: energy, activity: activity,
                        ascentRate: 0, effort: effort, timeOfDay: 0.5,
                        restingHeartRate: resting)
    }
}

/// A made-up person for the tuning test: their heart answers movement more
/// strongly than the priors expect, which is the case tuning exists for.
private struct Person {
    var resting: Double
    var walkGain: Double
    var runGain: Double
    var bias: Double

    func moment(index: Int, rng: inout SeededRandom) -> CadenceFeatures {
        var f = CadenceFeatures()
        f.restingHeartRate = resting
        f.timeOfDay = Double(index % 24) / 24
        switch index % 3 {
        case 0:
            f.activity = .stationary
            f.motionEnergy = rng.next() * 0.05
        case 1:
            f.activity = .walking
            f.stepCadence = 96 + rng.next() * 24
            f.motionEnergy = 0.25 + rng.next() * 0.2
        default:
            f.activity = .running
            f.stepCadence = 150 + rng.next() * 30
            f.motionEnergy = 0.9 + rng.next() * 0.5
            f.effort = 6 + rng.next() * 6
        }
        return f
    }

    func heartRate(for f: CadenceFeatures, rng: inout SeededRandom) -> Double {
        var hr = resting + bias
        switch f.activity {
        case .walking: hr += walkGain * (f.stepCadence / 108)
        case .running: hr += runGain * (f.stepCadence / 165)
        default: break
        }
        hr += (rng.next() - 0.5) * 4            // measurement noise
        return min(205, max(35, hr))
    }
}

/// Deterministic randomness, so a failing test fails the same way twice.
private struct SeededRandom {
    private var state: UInt64
    init(seed: UInt64) { state = seed == 0 ? 1 : seed }
    mutating func next() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }
}
