import XCTest
@testable import Cadence

/// The shared store's claim is that several apps can learn about the same person
/// without treading on each other, and that an app which shares nothing behaves
/// exactly as it did before. Both halves are stated here so they can fail.
///
/// The failure this is really guarding against is silent: a plain atomic write
/// per app is atomic and still wrong, because the last one to finish discards
/// everything the other learned. Nothing crashes; the estimate simply never
/// improves.
final class SharedStoreTests: XCTestCase {

    private var root: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cadence-tests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func observation(_ secondsAgo: Double, _ rate: Double,
                             _ origin: ObservationOrigin = .health) -> CadenceObservation {
        CadenceObservation(date: Date(timeIntervalSince1970: 1_700_000_000 - secondsAgo),
                           features: CadenceFeatures(), heartRate: rate, origin: origin)
    }

    // MARK: - Sharing nothing

    func testAnUnsharedStoreRoundTripsOneFile() {
        let store = CadenceStore(name: "solo", group: nil, root: root)
        var state = CadenceState()
        state.mapping.lowTempo = 77
        state.observations = [observation(60, 70), observation(30, 74)]
        store.save(state)

        let back = store.load()
        XCTAssertEqual(back.mapping.lowTempo, 77)
        XCTAssertEqual(back.observations.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Cadence/shared.json").path),
            "an app that shares nothing should not create a shared file")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Cadence/solo.json").path),
            "and should keep the single-file layout it always had")
    }

    // MARK: - Sharing

    func testTwoAppsSeeEachOthersHistory() {
        let a = CadenceStore(name: "a", group: "test", root: root)
        let b = CadenceStore(name: "b", group: "test", root: root)

        var fromA = CadenceState()
        fromA.observations = [observation(300, 64), observation(240, 66), observation(180, 68)]
        a.save(fromA)

        var fromB = CadenceState()
        fromB.observations = [observation(120, 72), observation(60, 75)]
        b.save(fromB)

        XCTAssertEqual(a.load().observations.count, 5,
                       "the first app should see what the second one learned")
        XCTAssertEqual(b.load().observations.count, 5,
                       "and the second should see the first's")
    }

    func testNeitherAppLosesTheOthersHistory() {
        let a = CadenceStore(name: "a", group: "test", root: root)
        let b = CadenceStore(name: "b", group: "test", root: root)

        var fromA = CadenceState()
        fromA.observations = [observation(300, 64)]
        a.save(fromA)

        // B loads, learns something, saves — the ordinary cycle.
        var loaded = b.load()
        loaded.observations.append(observation(60, 78))
        b.save(loaded)

        let after = a.load().observations
        XCTAssertEqual(after.count, 2)
        XCTAssertTrue(after.contains { $0.heartRate == 64 },
                      "the first app's reading must survive the second app saving")
        XCTAssertTrue(after.contains { $0.heartRate == 78 })
    }

    func testTheSameReadingIsNotCountedTwice() {
        let a = CadenceStore(name: "a", group: "test", root: root)
        let b = CadenceStore(name: "b", group: "test", root: root)
        // Both apps read the same sample out of HealthKit. They give it
        // different UUIDs, so only the content can tell it is one reading.
        let shared = observation(120, 71)
        var fromA = CadenceState(); fromA.observations = [shared]
        var fromB = CadenceState(); fromB.observations = [observation(120, 71)]
        a.save(fromA)
        b.save(fromB)

        XCTAssertEqual(a.load().observations.count, 1,
                       "one reading recorded by two apps is still one reading")
    }

    func testMappingsStayPrivateAndTheTrimDoesNot() {
        let a = CadenceStore(name: "a", group: "test", root: root)
        let b = CadenceStore(name: "b", group: "test", root: root)

        var fromA = CadenceState()
        fromA.mapping.lowTempo = 92
        fromA.mapping.highTempo = 176
        fromA.mapping.trim = 3
        a.save(fromA)

        // The realistic cycle: an app loads, changes what is its own, saves.
        var fromB = b.load()
        fromB.mapping.lowTempo = 60
        fromB.mapping.highTempo = 120
        b.save(fromB)

        XCTAssertEqual(a.load().mapping.lowTempo, 92,
                       "one app counting a heartbeat as a bar must not inherit another's tempo range")
        XCTAssertEqual(b.load().mapping.lowTempo, 60)
        XCTAssertEqual(b.load().mapping.trim, 3,
                       "the trim is a fact about the person and should carry across")
    }

    func testAFreshAppDoesNotUndoAnExistingTrim() {
        let a = CadenceStore(name: "a", group: "test", root: root)
        var fromA = CadenceState()
        fromA.mapping.trim = -4
        a.save(fromA)

        // A newly installed app saves before it has ever loaded — its mapping
        // still carries the default trim of zero, which must not be read as
        // "the listener wants no correction".
        let b = CadenceStore(name: "b", group: "test", root: root)
        b.save(CadenceState())

        XCTAssertEqual(a.load().mapping.trim, -4,
                       "a new app's default must not silently undo a real correction")
    }

    // MARK: - Joining

    func testAnAppsExistingHistoryIsCarriedIn() {
        // What the app had before it joined the group: the old single-file
        // layout, mapping and observations together.
        let legacy = CadenceStore(name: "a", group: nil, root: root)
        var old = CadenceState()
        old.mapping.lowTempo = 88
        old.observations = [observation(600, 61), observation(540, 63)]
        // Write it by hand into the place the shared store will look.
        let directory = root.appendingPathComponent("Cadence", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try! JSONEncoder().encode(old)
        try! data.write(to: directory.appendingPathComponent("a.json"))
        _ = legacy

        let joined = CadenceStore(name: "a", group: "test", root: root)
        let state = joined.load()
        XCTAssertEqual(state.observations.count, 2,
                       "joining a group must not throw away what the app already knew")
        XCTAssertEqual(state.mapping.lowTempo, 88, "and must keep its own mapping")

        // And a second app in the group now sees it.
        XCTAssertEqual(CadenceStore(name: "b", group: "test", root: root).load().observations.count, 2)
    }

    func testForgettingOneAppsTuningLeavesTheRest() {
        let a = CadenceStore(name: "a", group: "test", root: root)
        let b = CadenceStore(name: "b", group: "test", root: root)
        var fromA = CadenceState()
        fromA.observations = [observation(300, 64)]
        a.save(fromA)

        a.clear()
        XCTAssertEqual(b.load().observations.count, 1,
                       "one app starting over is not that app's decision to make for the others")
    }

    // MARK: - The merge itself

    func testMergeKeepsThePredictionBearingCopy() {
        var withPrediction = observation(120, 71)
        withPrediction.predicted = 69
        let without = observation(120, 71)
        let merged = CadenceStore.merge([without], [withPrediction])
        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.predicted, 69,
                       "the copy carrying a prediction is the one the error figure needs")
    }

    func testMergeIsOrderedByTime() {
        let merged = CadenceStore.merge([observation(60, 75)], [observation(300, 64)])
        XCTAssertEqual(merged.map(\.heartRate), [64, 75], "most recent last")
    }
}
