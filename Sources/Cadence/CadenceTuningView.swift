#if canImport(SwiftUI)
import SwiftUI

/// The tuning screen, shipped with the library so every app that uses Cadence
/// gets the same one.
///
/// Its job is to make an invisible thing checkable. The estimate is a guess
/// about the listener's body, and the only way to find out whether it is any
/// good is to measure the real thing and compare — so the screen is built around
/// entering that real number. If you are wearing a watch, the answer is already
/// on your wrist: read it and type it in. The field starts at whatever the model
/// currently believes, so correcting it is usually a couple of taps on the
/// stepper rather than typing at all.
///
/// Tapping along with a pulse is kept for when there is no watch in the room,
/// but it is the fallback rather than the method: a number read off a wrist is
/// exact, and fifteen seconds of tapping is an average with an opinion in it.
///
/// Every entry is both an answer and a lesson, and the error figure underneath
/// is the model's own record of how wrong it was *before* it was told.
///
/// Styled with system colors on purpose: it is a guest in somebody else's app.
public struct CadenceTuningView: View {
    @ObservedObject public var cadence: Cadence
    @State private var entered = ""
    @State private var hasTyped = false
    @State private var tapper = PulseTap()
    @State private var tapped: Double?
    @State private var lastTapAt = Date.distantPast
    @FocusState private var fieldFocused: Bool

    public init(cadence: Cadence) {
        self.cadence = cadence
    }

    public var body: some View {
        Form {
            estimateSection
            entrySection
            trimSection
            accuracySection
        }
        .task { await cadence.requestAuthorization() }
        .onAppear(perform: prefill)
        .onChange(of: cadence.estimate.heartRate) { _, _ in
            // Keep the field on the current estimate until the listener touches
            // it: the point is to correct what it believes, and a stale number
            // sitting in the box is a worse starting point than a live one.
            if !hasTyped && !fieldFocused { prefill() }
        }
    }

    // MARK: - Sections

    private var estimateSection: some View {
        Section("Right now") {
            HStack(alignment: .firstTextBaseline) {
                Text("\(Int(cadence.estimate.tempo.rounded()))")
                    .font(.system(size: 44, weight: .light, design: .rounded))
                    .monospacedDigit()
                Text("tempo")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(Int(cadence.estimate.heartRate.rounded())) bpm pulse")
                        .font(.callout)
                        .monospacedDigit()
                    Text(cadence.estimate.source.label)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("Doing") {
                Text(cadence.estimate.features.activity.label)
                    .foregroundStyle(.secondary)
            }
            LabeledContent("Confidence") {
                ProgressView(value: cadence.estimate.confidence)
                    .frame(width: 90)
            }
        }
    }

    private var enteredValue: Double? {
        guard let value = Double(entered.trimmingCharacters(in: .whitespaces)),
              value >= 30, value <= 220 else { return nil }
        return value
    }

    private func prefill() {
        entered = String(Int(cadence.estimate.heartRate.rounded()))
    }

    private func nudge(_ delta: Int) {
        let base = enteredValue ?? cadence.estimate.heartRate
        hasTyped = true
        entered = String(min(220, max(30, Int(base.rounded()) + delta)))
    }

    private var entrySection: some View {
        Section {
            HStack(spacing: 14) {
                Button { nudge(-1) } label: {
                    Image(systemName: "minus.circle.fill").font(.system(size: 28))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                TextField("bpm", text: $entered)
                    .font(.system(size: 40, weight: .light, design: .rounded))
                    .monospacedDigit()
                    .multilineTextAlignment(.center)
                    .focused($fieldFocused)
                    .onChange(of: entered) { _, _ in hasTyped = true }
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif

                Button { nudge(1) } label: {
                    Image(systemName: "plus.circle.fill").font(.system(size: 28))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

            Button {
                guard let value = enteredValue else { return }
                cadence.note(heartRate: value, origin: .manual)
                hasTyped = false
                fieldFocused = false
            } label: {
                Text(enteredValue.map { "Use \(Int($0.rounded())) bpm" } ?? "Enter a number between 30 and 220")
                    .frame(maxWidth: .infinity)
            }
            .disabled(enteredValue == nil)

            // The fallback, folded away: exact beats reading a watch, and this
            // for when there is no watch in the room.
            DisclosureGroup("No watch? Tap your pulse instead") {
                Button {
                    let now = Date()
                    if now.timeIntervalSince(lastTapAt) > 3 { tapper.reset(); tapped = nil }
                    lastTapAt = now
                    tapped = tapper.tap()
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 30))
                            .symbolEffect(.bounce, value: tapper.count)
                            .foregroundStyle(.pink)
                        Text(tapper.count == 0 ? "Tap in time with it"
                                               : "\(tapper.count) taps")
                            .font(.callout)
                        if let tapped {
                            Text("\(Int(tapped.rounded())) bpm")
                                .font(.title3.monospacedDigit())
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if let tapped {
                    Button("Use \(Int(tapped.rounded())) bpm from tapping") {
                        cadence.note(heartRate: tapped, origin: .tap)
                        tapper.reset()
                        self.tapped = nil
                    }
                }
            }
        } header: {
            Text("Teach it")
        } footer: {
            Text("Look at your watch and type what it says. Each reading is kept on this device and used to fit the estimate to you — and a reading taken while walking or climbing stairs teaches it far more than one taken sitting down.")
        }
    }

    private var trimSection: some View {
        Section {
            LabeledContent("Trim") {
                Text(cadence.mapping.trim == 0 ? "none"
                     : String(format: "%+.0f bpm", cadence.mapping.trim))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $cadence.mapping.trim, in: -20...20, step: 1) {
                Text("Trim")
            } minimumValueLabel: {
                Text("−20").font(.caption2)
            } maximumValueLabel: {
                Text("+20").font(.caption2)
            }
        } footer: {
            Text("If the estimate reads consistently high or low, nudge it. This shifts the estimated pulse, not the music.")
        }
    }

    private var accuracySection: some View {
        Section("How it is doing") {
            LabeledContent("Readings") {
                Text("\(cadence.calibration.observations)").monospacedDigit()
            }
            if let error = cadence.calibration.recentError {
                LabeledContent("Recent error") {
                    Text(String(format: "±%.0f bpm", error)).monospacedDigit()
                }
            }
            ForEach(ActivityClass.allCases, id: \.self) { activity in
                let count = cadence.calibration.coverage[activity] ?? 0
                if count > 0 {
                    LabeledContent(activity.label) {
                        Text("\(count)").monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            Button("Forget tuning", role: .destructive) { cadence.forgetTuning() }
        }
    }
}
#endif
