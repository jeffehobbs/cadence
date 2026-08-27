import Foundation

/// Everything Cadence remembers, split by what it is *about*.
///
/// The distinction matters more than it looks. `observations` are about the
/// person — their resting rate, how their heart answers a hill — and are
/// identical whichever app is asking. `mapping` is about the music: one app
/// counts a heartbeat as a bar of 12/8 and another as a quarter note, and a
/// mapping shared between them would be wrong in both. `trim` sits on the
/// mapping for historical reasons but belongs with the body: it means "the
/// estimate runs high" rather than "make the music faster".
///
/// So when several apps share a store, the observations and the trim are common
/// and the rest of the mapping stays private to each. When they do not — which
/// is the default, and what every existing app does — this is one file exactly
/// as before.
struct CadenceState: Codable {
    var mapping = TempoMapping()
    var observations: [CadenceObservation] = []
    /// Bumped when the shape of the model changes, so an old file's
    /// observations can be kept while anything derived is thrown away.
    var version = 1
}

/// The half that is about the person, and can be shared.
private struct SharedState: Codable {
    var version = 1
    var observations: [CadenceObservation] = []
    var trim: Double = 0
}

/// The half that is about this app's music, and cannot.
private struct LocalState: Codable {
    var version = 1
    var mapping = TempoMapping()
}

/// JSON in Application Support, or in an App Group container when one is given.
/// Small, local, and never sent anywhere — which is the only responsible place
/// for a file of somebody's heart rates.
struct CadenceStore {
    /// Lets one app keep separate tunings, and keeps tests off the real file.
    let name: String

    /// An App Group identifier, or nil to keep everything in this app's own
    /// container.
    ///
    /// With one, the observations move to a file every app in the group reads
    /// and writes, so a newly installed app knows the person on its first run
    /// instead of spending weeks at low confidence. Without one — the default —
    /// nothing about the on-disk layout or the behaviour changes at all.
    let group: String?

    /// Overrides where the files go — both the app's own directory and the
    /// group's. Tests only: a group container cannot be resolved without the
    /// entitlement, and a test that silently fell back to the real Application
    /// Support directory would be writing into whatever the developer had been
    /// listening to.
    ///
    /// It does *not* imply sharing. Whether the store shares is decided by
    /// `group` alone, so the unshared path can be tested somewhere harmless too.
    let root: URL?

    init(name: String, group: String? = nil, root: URL? = nil) {
        self.name = name
        self.group = group
        self.root = root
    }

    private var shares: Bool { group != nil }

    private func directory(_ base: URL?) -> URL? {
        guard let base else { return nil }
        let directory = base.appendingPathComponent("Cadence", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private var appSupport: URL? {
        try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                     appropriateFor: nil, create: true)
    }

    private var groupContainer: URL? {
        guard let group else { return nil }
        if let root { return root }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)
    }

    /// This app's own file. Holds the whole state when nothing is shared, and
    /// only the mapping when something is.
    private var localURL: URL? {
        directory(root ?? appSupport)?.appendingPathComponent("\(name).json")
    }

    /// The file every app in the group reads and writes. Nil when there is no
    /// group, or when the container cannot be resolved — which is what happens
    /// if the entitlement is missing, and is why that case has to fall back to
    /// the unshared layout rather than losing the data.
    private var sharedURL: URL? {
        guard shares else { return nil }
        return directory(groupContainer)?.appendingPathComponent("shared.json")
    }

    // -----------------------------------------------------------------------

    func load() -> CadenceState {
        let local = read(LocalState.self, at: localURL)
        guard let sharedURL else {
            // No group, or no container: the old single-file layout, unchanged.
            return read(CadenceState.self, at: localURL) ?? CadenceState()
        }

        // Anything this app learned before it joined the group is still in its
        // own file. Fold it in — once, because after the first save the local
        // file holds only a mapping and there is nothing left to migrate.
        let legacy = read(CadenceState.self, at: localURL)?.observations ?? []

        var state = CadenceState()
        var shared = SharedState()
        coordinateWrite(sharedURL) { url in
            shared = read(SharedState.self, at: url) ?? SharedState()
            let merged = CadenceStore.merge(shared.observations, legacy)
            if merged.count != shared.observations.count {
                shared.observations = merged
                write(shared, to: url)
            } else {
                shared.observations = merged
            }
        }

        state.observations = shared.observations
        state.mapping = local?.mapping ?? read(CadenceState.self, at: localURL)?.mapping ?? TempoMapping()
        // The trim is the body's, not the music's.
        state.mapping.trim = shared.trim
        return state
    }

    func save(_ state: CadenceState) {
        guard let sharedURL else {
            write(state, to: localURL)
            return
        }

        var local = LocalState()
        local.mapping = state.mapping
        write(local, to: localURL)

        // Read, merge, write — under a coordinator, so two apps saving at the
        // same moment cannot overwrite each other. A plain atomic write would
        // be atomic and still wrong: the last one to finish would silently
        // discard everything the other had learned, and the only symptom would
        // be an estimate that never improves.
        coordinateWrite(sharedURL) { url in
            var shared = read(SharedState.self, at: url) ?? SharedState()
            shared.observations = CadenceStore.merge(shared.observations, state.observations)
            // A zero trim is not written over a real one.
            //
            // Zero is both the default and a legal value, so "the listener set
            // it to zero" and "this app has never had a trim" are the same
            // bytes. Of the two readings, the safe one is the second: an app
            // saving for the first time should not silently undo a correction
            // the person made in another app months ago. `forgetTuning` is how
            // a trim is actually cleared.
            if state.mapping.trim != 0 { shared.trim = state.mapping.trim }
            write(shared, to: url)
        }
    }

    func clear() {
        if let localURL { try? FileManager.default.removeItem(at: localURL) }
        // The shared file is deliberately left alone. "Forget my tuning" is one
        // app saying it wants to start over; it is not that app's business to
        // throw away what the others have learned about the same person.
    }

    // -----------------------------------------------------------------------

    /// Union of two histories, most recent last.
    ///
    /// Deduplicated by when the reading happened, what it said and where it came
    /// from, rather than by `id` — two apps recording the same HealthKit sample
    /// generate different UUIDs for it, so ids would merge nothing. Seconds are
    /// enough resolution: readings arrive at most every forty-five.
    static func merge(_ a: [CadenceObservation], _ b: [CadenceObservation]) -> [CadenceObservation] {
        func key(_ o: CadenceObservation) -> String {
            "\(Int(o.date.timeIntervalSince1970))|\(Int(o.heartRate.rounded()))|\(o.origin.rawValue)"
        }
        var seen: [String: CadenceObservation] = [:]
        for o in a + b {
            let k = key(o)
            // Keep whichever copy carries a prediction: that is the one the
            // error figure on the tuning screen can be computed from.
            if let existing = seen[k], existing.predicted != nil, o.predicted == nil { continue }
            seen[k] = o
        }
        return seen.values.sorted { $0.date < $1.date }
    }

    // -----------------------------------------------------------------------

    private func read<T: Decodable>(_ type: T.Type, at url: URL?) -> T? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func write<T: Encodable>(_ value: T, to url: URL?) {
        guard let url, let data = try? JSONEncoder().encode(value) else { return }
        // `.completeFileProtection` is an iOS thing: this is health data at rest
        // and should be unreadable while the phone is locked. Asking for it on
        // macOS makes the write *fail*, which — swallowed by a `try?` — looked
        // exactly like a tuning that would not persist.
        #if os(iOS)
        let options: Data.WritingOptions = [.atomic, .completeFileProtection]
        #else
        let options: Data.WritingOptions = [.atomic]
        #endif
        do {
            try data.write(to: url, options: options)
        } catch {
            NSLog("Cadence: could not save tuning — \(error.localizedDescription)")
        }
    }

    private func coordinateWrite(_ url: URL, _ body: (URL) -> Void) {
        var error: NSError?
        NSFileCoordinator().coordinate(writingItemAt: url, options: [], error: &error) { url in
            body(url)
        }
        if let error {
            NSLog("Cadence: could not coordinate the shared store — \(error.localizedDescription)")
            // Better a private history than none: fall back to writing nothing
            // rather than clobbering the shared file outside the coordinator.
        }
    }
}
