import Foundation

#if os(iOS)
import HealthKit

/// The physiological side: a real heart rate when something is measuring one,
/// and the baseline the model expresses everything relative to.
///
/// Read-only, four types, and nothing written back. A phone on its own has no
/// heart-rate sensor, so on most days this supplies the resting rate and the
/// effort figure and nothing else — which is exactly the case the model exists
/// to cover. When a watch *is* on, its samples arrive here and become both the
/// answer and the training data.
@MainActor
final class HealthSource {
    private let store = HKHealthStore()
    private var heartRateQuery: HKAnchoredObjectQuery?
    private var anchor: HKQueryAnchor?
    private var effortTimer: Timer?

    private(set) var restingHeartRate: Double?
    private(set) var effort: Double = 0
    /// The most recent measured heart rate, and when it was measured.
    private(set) var latest: (bpm: Double, date: Date)?

    /// Called on the main actor whenever a fresh sample arrives.
    var onHeartRate: ((Double, Date) -> Void)?

    static var isAvailable: Bool { HKHealthStore.isHealthDataAvailable() }

    private var readTypes: Set<HKObjectType> {
        var types: Set<HKObjectType> = []
        if let hr = HKObjectType.quantityType(forIdentifier: .heartRate) { types.insert(hr) }
        if let resting = HKObjectType.quantityType(forIdentifier: .restingHeartRate) { types.insert(resting) }
        if let energy = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) { types.insert(energy) }
        if let hrv = HKObjectType.quantityType(forIdentifier: .heartRateVariabilitySDNN) { types.insert(hrv) }
        return types
    }

    func requestAuthorization() async -> CadenceAuthorization {
        guard Self.isAvailable else { return .unavailable }
        do {
            try await store.requestAuthorization(toShare: [], read: readTypes)
            // HealthKit deliberately never reveals read permission — asking
            // would leak the fact that a type has no data — so the honest answer
            // is "we asked", and whether anything arrives is the real test.
            return .granted
        } catch {
            return .denied
        }
    }

    func start() {
        guard Self.isAvailable else { return }
        startHeartRateStream()
        refreshResting()
        refreshEffort()
        effortTimer?.invalidate()
        effortTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshEffort()
                self?.refreshResting()
            }
        }
    }

    func stop() {
        if let heartRateQuery { store.stop(heartRateQuery) }
        heartRateQuery = nil
        effortTimer?.invalidate()
        effortTimer = nil
    }

    /// An anchored query rather than a one-shot: it delivers what is already
    /// there and then keeps delivering, which is what turns a watch on the
    /// listener's wrist into a live feed without polling.
    private func startHeartRateStream() {
        guard heartRateQuery == nil,
              let type = HKObjectType.quantityType(forIdentifier: .heartRate) else { return }
        // Only what is recent: the point is the heart rate *now*, and a query
        // that hands back a month of history at launch is a slow way to learn
        // nothing new.
        let predicate = HKQuery.predicateForSamples(withStart: Date().addingTimeInterval(-3_600),
                                                    end: nil, options: .strictEndDate)
        let handler: (HKAnchoredObjectQuery, [HKSample]?, [HKDeletedObject]?, HKQueryAnchor?, Error?) -> Void = {
            [weak self] _, samples, _, newAnchor, _ in
            Task { @MainActor in
                guard let self else { return }
                if let newAnchor { self.anchor = newAnchor }
                let unit = HKUnit.count().unitDivided(by: .minute())
                for sample in (samples as? [HKQuantitySample] ?? []).sorted(by: { $0.endDate < $1.endDate }) {
                    let bpm = sample.quantity.doubleValue(for: unit)
                    guard bpm > 25, bpm < 240 else { continue }
                    self.latest = (bpm, sample.endDate)
                    self.onHeartRate?(bpm, sample.endDate)
                }
            }
        }
        let query = HKAnchoredObjectQuery(type: type, predicate: predicate, anchor: anchor,
                                          limit: HKObjectQueryNoLimit, resultsHandler: handler)
        query.updateHandler = handler
        heartRateQuery = query
        store.execute(query)
    }

    private func refreshResting() {
        guard let type = HKObjectType.quantityType(forIdentifier: .restingHeartRate) else { return }
        let sort = NSSortDescriptor(key: HKSampleSortIdentifierEndDate, ascending: false)
        let query = HKSampleQuery(sampleType: type, predicate: nil, limit: 1,
                                  sortDescriptors: [sort]) { [weak self] _, samples, _ in
            guard let sample = samples?.first as? HKQuantitySample else { return }
            let bpm = sample.quantity.doubleValue(for: HKUnit.count().unitDivided(by: .minute()))
            Task { @MainActor in
                guard bpm > 25, bpm < 120 else { return }
                self?.restingHeartRate = bpm
            }
        }
        store.execute(query)
    }

    /// Active energy over the last ten minutes, as kilocalories a minute. A
    /// blunt instrument, and the only effort signal a phone alone ever has.
    private func refreshEffort() {
        guard let type = HKObjectType.quantityType(forIdentifier: .activeEnergyBurned) else { return }
        let start = Date().addingTimeInterval(-600)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: nil, options: .strictStartDate)
        let query = HKStatisticsQuery(quantityType: type, quantitySamplePredicate: predicate,
                                      options: .cumulativeSum) { [weak self] _, statistics, _ in
            let kcal = statistics?.sumQuantity()?.doubleValue(for: .kilocalorie()) ?? 0
            Task { @MainActor in
                self?.effort = max(0, min(25, kcal / 10))
            }
        }
        store.execute(query)
    }
}
#endif
