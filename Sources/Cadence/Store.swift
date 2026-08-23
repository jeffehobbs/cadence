import Foundation

/// Everything Cadence remembers: the listener's corrections and the
/// observations the model is fitted from.
///
/// The fitted weights are deliberately *not* stored. They are a pure function of
/// the observations and the priors, so keeping them would only create a second
/// copy that could disagree with the first — and refitting twelve unknowns at
/// launch costs less than reading the file did.
struct CadenceState: Codable {
    var mapping = TempoMapping()
    var observations: [CadenceObservation] = []
    /// Bumped when the shape of the model changes, so an old file's
    /// observations can be kept while anything derived is thrown away.
    var version = 1
}

/// JSON in Application Support. Small, local, and never sent anywhere — which
/// is the only responsible place for a file of somebody's heart rates.
struct CadenceStore {
    /// Lets one app keep separate tunings, and keeps tests off the real file.
    let name: String

    private var url: URL? {
        guard let base = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                      in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else {
            return nil
        }
        let directory = base.appendingPathComponent("Cadence", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(name).json")
    }

    func load() -> CadenceState {
        guard let url, let data = try? Data(contentsOf: url),
              let state = try? JSONDecoder().decode(CadenceState.self, from: data) else {
            return CadenceState()
        }
        return state
    }

    func save(_ state: CadenceState) {
        guard let url, let data = try? JSONEncoder().encode(state) else { return }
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

    func clear() {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
