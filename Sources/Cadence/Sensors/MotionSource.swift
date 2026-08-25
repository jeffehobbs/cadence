import Foundation

#if os(iOS)
import CoreMotion

/// What the phone can tell about movement, at the lowest power it can manage.
///
/// A passive-listening app is running for hours with the screen off, so the
/// sampling here is deliberately modest: the pedometer and the activity
/// classifier are both coprocessor-backed and effectively free, and the only
/// thing that costs anything is the accelerometer stream — which is why it is
/// optional, slow, and the first thing to switch off.
@MainActor
final class MotionSource {
    private let pedometer = CMPedometer()
    private let activityManager = CMMotionActivityManager()
    private let motion = CMMotionManager()

    private(set) var stepCadence: Double = 0
    private(set) var activity: ActivityClass = .unknown
    private(set) var ascentRate: Double = 0
    private(set) var motionEnergy: Double = 0

    /// The accelerometer stream. Worth about a percent of battery an hour, and
    /// worth having: it is the only signal that separates fidgeting in a chair
    /// from actually sitting still, and the only one at all when the pedometer
    /// says nothing because the phone is on a table.
    var usesAccelerometer = true

    private var running = false
    private var floorsAtStart: Int = 0
    private var floorsStartDate = Date()

    static var isAvailable: Bool {
        CMPedometer.isStepCountingAvailable() || CMMotionActivityManager.isActivityAvailable()
    }

    /// CoreMotion's own permission state. Activity is the one that prompts.
    static var authorization: CadenceAuthorization {
        guard CMMotionActivityManager.isActivityAvailable() else { return .unavailable }
        switch CMMotionActivityManager.authorizationStatus() {
        case .authorized:   return .granted
        case .denied, .restricted: return .denied
        case .notDetermined: return .undetermined
        @unknown default:    return .undetermined
        }
    }

    func start() {
        guard !running else { return }
        running = true

        if CMPedometer.isStepCountingAvailable() {
            pedometer.startUpdates(from: Date()) { [weak self] data, _ in
                guard let data else { return }
                Task { @MainActor in
                    guard let self else { return }
                    // `currentCadence` is steps per second and is nil when the
                    // listener is not moving — which is information, not a
                    // failure, so it reads as zero rather than as "unknown".
                    let steps = (data.currentCadence?.doubleValue ?? 0) * 60
                    // …and it is not always right. A phone being picked up,
                    // turned over and put down produces step-shaped
                    // accelerations, and the pedometer will report a brisk walk
                    // for a few seconds while the activity classifier is still
                    // saying — correctly — that nobody has gone anywhere.
                    // Believing the pedometer over the classifier is what makes
                    // handling the phone look like exercise, and pace is the
                    // heaviest term in the model.
                    self.stepCadence = self.activity == .stationary ? 0 : steps
                    if let floors = data.floorsAscended?.intValue {
                        let minutes = max(1.0 / 60, Date().timeIntervalSince(self.floorsStartDate) / 60)
                        self.ascentRate = max(0, Double(floors - self.floorsAtStart) / minutes)
                        // Roll the window forward so a flight of stairs an hour
                        // ago stops counting as climbing now.
                        if minutes > 3 {
                            self.floorsAtStart = floors
                            self.floorsStartDate = Date()
                        }
                    }
                }
            }
        }

        if CMMotionActivityManager.isActivityAvailable() {
            activityManager.startActivityUpdates(to: .main) { [weak self] activity in
                guard let self, let activity else { return }
                self.activity = Self.classify(activity)
            }
        }

        if usesAccelerometer && motion.isDeviceMotionAvailable {
            motion.deviceMotionUpdateInterval = 0.2
            motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
                guard let self, let data else { return }
                let a = data.userAcceleration
                let magnitude = (a.x * a.x + a.y * a.y + a.z * a.z).squareRoot()
                // Capped before it is averaged. Walking peaks at a few tenths
                // of a g; picking the phone up off a table peaks at several,
                // and uncapped a single flick counts for more than a minute of
                // walking. The question this feature answers is how much the
                // *body* is moving, and a body cannot do 3 g.
                let capped = min(0.5, magnitude)
                // Slow exponential average: this is a measure of how much the
                // body is moving over a minute or so, not of any one movement.
                self.motionEnergy += (capped - self.motionEnergy) * 0.02
            }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        pedometer.stopUpdates()
        activityManager.stopActivityUpdates()
        motion.stopDeviceMotionUpdates()
        stepCadence = 0
        motionEnergy = 0
    }

    private static func classify(_ activity: CMMotionActivity) -> ActivityClass {
        // Ordered by how much each one moves a heart rate, because CoreMotion
        // happily reports several at once — walking in a car is walking.
        if activity.running   { return .running }
        if activity.cycling   { return .cycling }
        if activity.walking   { return .walking }
        if activity.automotive { return .automotive }
        if activity.stationary { return .stationary }
        return .unknown
    }
}
#endif
