# Cadence

A Swift package that gives an app a **tempo that follows the listener's pulse** —
including on the very common day when nothing is measuring their pulse at all.

```swift
import Cadence

let cadence = Cadence(name: "meter")     // one tuning per app
await cadence.requestAuthorization()
cadence.start()

cadence.estimate.tempo        // beats per minute, slew-limited, ready to use
cadence.estimate.heartRate    // what it thinks the pulse is
cadence.estimate.source       // .measured, .extrapolated or .modeled
```

And the screen that makes it honest, shipped with the package:

```swift
CadenceTuningView(cadence: cadence)
```

## The problem it exists for

A phone has no heart-rate sensor. Most listening happens with no watch on. So an
app that wants to move with the body has three cases to handle, and Cadence
covers all three in one number:

| | what happens |
|---|---|
| **measured** | A HealthKit sample from the last ninety seconds. Used as it is. |
| **extrapolated** | An older sample, carried forward by how much the model says things have changed since — and fading toward the model as it ages. A five-minute-old resting reading is still the best thing known about someone, unless they have started running, and the delta is exactly what notices that. |
| **modeled** | No measurement. Pace, movement, climbing, effort, time of day and the listener's own resting rate, through a model fitted to them. |

## How the estimate works

Everything is predicted as **elevation above resting heart rate**, not as an
absolute rate. A resting 48 and a resting 74 are different people; what walking
upstairs adds to each of them is much more alike. HealthKit supplies the
baseline, and the model supplies the distance above it.

The model is a twelve-term linear fit over: step rate and step rate squared
(effort is not linear in pace), walking / running / cycling / in-a-vehicle,
broadband movement, floors per minute, active kilocalories per minute, and the
circadian sine and cosine.

It is fitted by **ridge regression toward the priors rather than toward zero**.
With no observations the model is exactly the shipped prior; with a few it moves
a little; with hundreds it is mostly the listener's own data. A plain ridge would
shrink an untrained model toward "no elevation ever" — worse than the guess it
started with, which is the trap in every feature that claims to learn about you
and starts out empty.

## How the tuning works

Every real measurement is stored with what the phone could see at that moment,
and the model is refitted from all of them. There are two ways one arrives:

- **HealthKit**, whenever a watch is writing samples. Rate-limited to one
  observation every 45 seconds — a watch reports every few seconds while sitting
  still, and without the limit the fit would be dominated by the one activity
  that needs no help.
- **Typing in what your watch says**, in the tuning screen. The field starts at
  whatever the model currently believes, so correcting it is usually a couple of
  taps on the stepper rather than typing at all. A number read off a wrist is
  exact, which is why this is the method rather than the fallback.
- **Tapping along with a pulse**, folded away behind a disclosure in the same
  screen, for when there is no watch in the room. Fifteen seconds of tapping is a
  real heart rate — an average with an opinion in it, but a real one.

Older evidence counts for less — a 30-day half-life, because fitness, medication
and life all change. Each observation also records **what the model predicted
before it was told the answer**, so the error shown on the tuning screen is
genuinely out-of-sample rather than the residual of a fit that already contains
it.

There is also a **trim**, in beats per minute: the listener's own correction for
an estimate that reads consistently high or low. It shifts the estimated pulse,
not the music.

## From pulse to tempo

`TempoMapping` is the last step, and the default is the literal one — the music
beats at your pulse. What the mapping adds is what makes the literal version
musical:

- **Folding**, not clamping: a resting 52 becomes 104, which is the same pulse.
  Clamping would quietly stop tracking.
- **A slew limit** of 8 BPM per minute, so a tempo that has somewhere to go gets
  there over a minute rather than lurching.
- A **banded** mode for apps that want the body's shape without its absolute
  numbers.

## Privacy

Read-only, four HealthKit types (heart rate, resting heart rate, heart rate
variability, active energy), nothing written back, nothing uploaded. The
observations live in one JSON file in Application Support, written with
`.completeFileProtection` so it is unreadable while the phone is locked.
`forgetTuning()` deletes them.

A host app needs, in its own target:

- `NSHealthShareUsageDescription` and `NSMotionUsageDescription`
- the `com.apple.developer.healthkit` entitlement
- a `PrivacyInfo.xcprivacy` ([Meter's](https://github.com/jeffehobbs/meter/blob/main/Sources/iOS/PrivacyInfo.xcprivacy) is a working example)

## Adding it

Built for, and used by, [Meter](https://github.com/jeffehobbs/meter) — whose iOS
app is a working example of everything below.

```swift
// Package.swift
.package(path: "../cadence")
```

or, in an XcodeGen project:

```yaml
packages:
  Cadence:
    path: ../cadence
targets:
  YourApp:
    dependencies:
      - package: Cadence
```

## Tests

`swift test` — twelve of them, and they are the library's claims stated so they
can fail:

- the priors are ordered (running reads higher than walking reads higher than
  sitting) and a prediction is always a heart rate;
- **tuning beats the prior on someone unusual**: a synthetic person with a low
  resting rate and a much bigger response to moving, 220 observations, held-out
  error cut to under 60% of the prior's and inside 8 BPM;
- old evidence barely moves the weights and recent evidence does;
- a resting pulse folds into a musical range, and the tempo moves at the speed of
  a mood;
- a pulse tap reads the median interval, so one late tap does not skew it;
- and the state survives a round trip.

The sensors are compiled out on macOS, which is what lets all of that run under
`swift test` without a device.

## Sharing one history between apps

Several apps by the same developer are usually asking about the same person, and
there is no reason each should learn them from scratch. Pass an App Group and
the *observations* become common:

```swift
let cadence = Cadence(name: "counter", group: "group.example.apps")
```

What is shared and what is not follows from what the data is *about*:

- **Observations are about the body** — the resting rate, how the heart answers a
  hill — and are identical whichever app is asking. Shared.
- **The mapping is about the music.** One app may count a heartbeat as a bar of
  12/8 and another as a quarter note; a mapping shared between them would be
  wrong in both. Private to each app.
- **The trim is about the body**, despite living on the mapping: it means "the
  estimate runs high", not "make the music faster". Shared.

The default is `nil`, which is byte-for-byte the behaviour every existing app
already has: one file, in its own container.

### What it costs

One entitlement key per app, the App Group capability on each App ID (free —
`-allowProvisioningUpdates` enables it), and the identifier passed to `Cadence`.
Nothing else changes.

### What it is careful about

- **Writes are coordinated and merged, not overwritten.** Two apps saving at the
  same moment would otherwise leave the last one to finish silently discarding
  everything the other learned — nothing crashes, the estimate just never
  improves.
- **Readings are deduplicated by content**, not by `id`. Two apps recording the
  same HealthKit sample give it different UUIDs, so ids would merge nothing.
- **Joining carries the app's existing history in**, once, so an app that has
  been learning for months does not restart at zero.
- **A zero trim is never written over a real one.** Zero is both the default and
  a legal value, so a newly installed app saving for the first time must not be
  read as the listener asking for no correction.
- **`forgetTuning` leaves the shared file alone.** One app starting over is not
  that app's decision to make for the others.
