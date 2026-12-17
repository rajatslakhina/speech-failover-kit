# SpeechFailover

**Hot failover for on-device speech recognition. When the engine transcribing a dictation crashes or hangs, another one takes over mid-sentence. It re-hears whatever the failed engine had not finalized, never transcribes the same audio twice, and marks any audio it could not re-hear as lost in the transcript instead of skipping it.**

Engine-agnostic Swift 6 package: it ships the failover core, a deterministic scripted engine and SwiftUI views, not adapters for real recognisers (see [Honest limits](#honest-limits) and the [adapter sketch](#what-an-adapter-looks-like)).

**Demo app:** [speech-failover-demo-app](https://github.com/rajatslakhina/speech-failover-demo-app), five reproducible failure scenarios on the iOS Simulator. Below, the large model hangs, the deadline fires, and 0.85 s it had not finalized has already left the replay buffer, so it is declared lost (red) instead of silently skipped:

<img src="https://raw.githubusercontent.com/rajatslakhina/speech-failover-demo-app/main/Demo/Screenshots/hang.png" width="320" alt="Demo app after a hang: 15 words transcribed, 0.85 s declared lost, one engine switch">

```swift
let session = try TranscriptionSession(
    engines: [largeLocalModel, systemRecognizer, compactModel], // priority order
    locale: "en-US",
    policy: FailoverPolicy(maxFailovers: 3, callTimeout: .seconds(2), startTimeout: .seconds(15)),
    conditions: { currentDeviceConditions() })                  // memory, thermal, installed models
await session.start()
for try await chunk in microphone { try await session.ingest(chunk) }
let transcript = await session.finish()
// Every frame is now covered by an engine's finalization promise or by a declared gap:
print(transcript.finalized.map(\.text), transcript.gaps, transcript.failovers)
```

## Why this matters

An iOS app that does speech-to-text on device no longer has one engine. It has the system recogniser, an open model it downloaded, perhaps a smaller model for older phones, and a server for when none of those fit. The usual design picks one per session and hopes. When that engine dies 40 seconds into a dictation (memory pressure kills the model, a thermal event, a bug in a native runtime) the app either throws the dictation away or restarts recognition from "now", quietly dropping the stretch the old engine had heard but not yet finalized.

Switching engines is the easy part. The hard part is the **seam**:

- The old engine had *heard* audio it had not *finalized*. Streaming recognisers finalize with a lag (they wait for right-hand context), so at the moment of failure there is audio that only the dead engine knew about.
- If the new engine re-hears too little, words fall into the seam and vanish without trace.
- If it re-hears too much, it re-recognises words already in the transcript, and they appear twice.
- If the audio it needs is no longer in memory, the honest answer is "this part is lost", and nothing in a typical pipeline can even express that.

This package makes the seam a contract you can test.

## The design

```
 mic ─▶ AudioRingBuffer ─▶ current RecognitionStream ─▶ TranscriptLedger ─▶ SessionSnapshot
          (bounded,          (one call at a time;         (watermark rule)     (+ TranscriptAuditor)
           replayable)        every call has a deadline)
                 ▲                      │ throws / times out
                 │                      ▼
                 └──── rewind ◀── EngineRouter (locale, model installed, memory, thermal, failure allowance)
```

**One number settles everything: the watermark.** Engines report two kinds of events, as Apple's `SpeechAnalyzer` already does: a *volatile* hypothesis that may still change, and *finalized* words plus a promise, `through`, that all audio before that frame is final (including silence that produced no words). The ledger keeps a watermark: everything before it is settled, either by an engine's finalized promise or by a declared gap. Everything after it is not.

**Failover rewinds to the watermark.** When an engine throws, or a call runs past its deadline, the session asks the router for the next eligible engine and replays the buffered audio from the watermark, minus a short pre-roll (default 0.5 s at 16 kHz), so the new engine starts with acoustic context instead of cold at a word boundary. Replay is whole buffered chunks, so the engine can hear a little more than the pre-roll; the failover record states exactly where it started.

**One rule removes duplicates: a finalized word is accepted only if it starts at or after the watermark.** Words the new engine re-recognises in the replayed audio start behind the watermark and are dropped, never appended twice. Every drop is counted under its reason: `droppedDuplicates` (audio already transcribed, heard again), `droppedInsideGaps` (the word lies in audio already declared lost) and `droppedStraddling` (the one case a word can go missing without a gap; see the engine contract below).

**Loss is declared, not skipped.** If the replay buffer no longer holds audio the failed engine had not finalized, `[watermark, oldest buffered frame)` becomes a declared gap and the failover record says so. The same happens when a producer outruns a stuck engine and audio is evicted before anyone heard it (`overruns`), when the failover budget runs out, on `cancel()`, and for anything the last engine declines to finalize at `finish()`. `finish()` closes the books: afterwards `watermark == audioEnd` (`isFullyAccounted`). That is a postcondition the session establishes by construction, not a detector; what it proves is that nothing is left *unaccounted*, and the declared gaps say how much was lost.

**Every engine call has a deadline.** A hung engine is the failure mode that wrecks dictation UX, because nothing throws. `feed` and `finish` race `callTimeout`; `makeStream` races `startTimeout`, which is separate because starting an engine can mean loading a model. The loser is cancelled, and the abandoned stream's `cancel()` is called so it can release its model. The timer is injectable, so the tests fire it at the moment a test engine starts hanging rather than waiting on wall-clock time.

**Stale results are fenced.** Each stream has an epoch. After every `await` on an engine call the session checks the epoch is unchanged before applying the result, so a late answer from a stream that was replaced or cancelled is discarded.

**Routing is pure.** `EngineRouter` filters the caller's priority list by locale, installed model asset, resident memory and thermal state, and by each engine's failure allowance (`failuresPerEngine`). It never reorders: product intent (prefer the private on-device model) belongs to the app; the router only enforces what the device can run right now. It re-reads `DeviceConditions` at every failover, so an engine skipped for heat at the start can be chosen later.

### The engine contract

An engine's `.finalized(words, through:)` promise must not fall inside a word it has not finalized yet. If it does, that word is later dropped (`droppedStraddling`), because the session has already settled the audio it starts in. This is the one path where a spoken word can be missing without a declared gap, which is why it has its own counter and its own warning in the demo UI. An honest engine never triggers it: the property test asserts `droppedStraddling == 0` across all its runs.

### Types

| Type | Role |
|---|---|
| `TranscriptionSession` (actor) | Owns the buffer, the current stream, the ledger and the failover loop. `start`, `ingest`, `finish`, `cancel`, `snapshot`. |
| `TranscriptionEngine`, `RecognitionStream` | The port a real engine adapter implements (`makeStream`; `feed`, `finish`, `cancel`). |
| `AudioRingBuffer` | Bounded replay window; evicts whole chunks in O(1) amortised; binary-searched reads. |
| `TranscriptLedger` | The watermark rule, gap declaration, drop counters, clamping of over-claiming engines. |
| `EngineRouter` | Pure eligibility filter with a typed reason for every rejection. |
| `FailoverPolicy` | `maxFailovers`, `failuresPerEngine`, `callTimeout`, `startTimeout`, `replayBufferFrames`, `replayPrerollFrames`. |
| `TranscriptAuditor` | Re-checks any transcript's structure: order, overlap, bounds, gap disjointness, settlement. |
| `ScriptedEngine` | Deterministic engine for tests and demos, with crash, hang, start and finish faults. |
| `SpeechFailoverUI` | `TranscriptTimelineView`, `TranscriptTextView` and `FailoverPlaygroundView`, used by the demo app. |

## Trade-offs and rejected alternatives

- **Drop, don't trim, a word that crosses the watermark.** Trimming text to a time boundary is not meaningful, and keeping it would risk a duplicate. A dropped word is counted; a duplicated word is invisible.
- **Rejected: dedupe by text.** Matching "the" against "the" across engines fails exactly when it matters: repeated words, different casing and punctuation between engines, homophones. Time ranges are the only identity two engines share.
- **Rejected: restart recognition "from now".** Simple, and it silently loses the whole finalization lag on every failure; the slower an engine finalizes, the more each failover drops.
- **Rejected: run two engines in parallel and merge.** It removes the seam but doubles memory and power for the whole session on a phone, to protect against a rare event. Replay pays only when a failure happens.
- **Bounded buffer instead of keeping all audio.** Memory is bounded by `replayBufferFrames` (10 s of 16 kHz mono `Float` samples is 640 KB). The cost is that a failover after a long unfinalized stretch declares loss; size the buffer above your slowest engine's finalization lag plus the pre-roll.
- **One watermark, no gaps ahead of it.** When a stuck engine is outrun and audio is evicted before it heard it, the gap is declared from the watermark, so audio the engine heard but had not finalized is declared lost with it. Keeping gaps ahead of the watermark would save those words at the cost of a much harder invariant; overruns only happen to producers that do not await `ingest`.
- **Failure budget per session.** Without `maxFailovers`, a device that cannot run any engine cycles forever. With it, the session stops and declares the rest lost: a bounded, explained failure.
- **Pull-style `feed` returning events.** Real recognisers are push-based; an adapter buffers their callbacks between `feed` calls. Pull keeps the ordering argument simple: one task calls the engine at a time.

## What an adapter looks like

Not part of the package and not compiled here; a sketch of where each piece of an Apple `SpeechAnalyzer` session (iOS 26+) maps:

```swift
// makeStream: create SpeechTranscriber(locale:…, reportingOptions: [.volatileResults],
//   attributeOptions: [.audioTimeRange]) and a SpeechAnalyzer over an AsyncStream<AnalyzerInput>.
// feed(chunk):  yield the chunk's PCM as AnalyzerInput; drain the results received so far:
//   - results with isFinal == false           -> .volatile(words)
//   - results with isFinal == true            -> words for .finalized, with ranges from audioTimeRange
//   - analyzer.volatileRange?.start (or the end of the input if it is nil) -> `through`
// finish():     finalize through the end of input, drain the last results, return .finalized.
// cancel():     cancel the analysis and release the model.
```

`SpeechAnalyzer.volatileRange` is documented as the range whose results may still change, so its start is exactly the `through` promise. Convert `CMTime` to frames at the session's sample rate.

## Honest limits

- **No real engine adapters ship here.** The demo and tests use `ScriptedEngine`. A `SpeechAnalyzer` adapter (sketched above) or an open-model runtime adapter is the next thing to build, and where the `through` promise must be derived from each engine's own finalization signal.
- **An engine that breaks the `through` contract can lose a word without a gap** (counted in `droppedStraddling`, never silent in the snapshot).
- **Timeouts need cooperative cancellation.** An engine call that ignores task cancellation cannot be abandoned: the deadline fires, but the session still waits for the call to return.
- **Word timing must be engine-consistent.** The watermark rule assumes engines report word ranges on the same audio clock. An engine with a constant offset needs an adapter that corrects it.
- **No audio is transcribed twice, but text across the seam can still be imperfect.** If a replacement engine segments a phrase differently (one word where the old engine heard two), the part behind the watermark is dropped and the rest kept.
- **`ingest` gives backpressure only to a producer that awaits it.** A producer that does not await can outrun a stuck engine; that audio is declared lost (`overruns`).
- **Platforms:** iOS 17 and macOS 14, the two CI builds. Swift 6 tools and language mode.

## Verification

CI (`.github/workflows/ci.yml`, macOS 26 runners) runs on pushes to `main` and on pull requests:

1. `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors` on macOS.
2. A **mutation check** (`scripts/mutation-test.py`): 33 deliberate bugs in the core (no de-duplication, no replay, pre-roll ignored, evicted audio skipped silently, no timeouts, unbounded buffer, budget not enforced, stale results applied after cancel, auditor blind to duplicates, …). Each must make the test suite fail, or the job fails.
3. `xcodebuild build` of both modules for the iOS Simulator with warnings as errors.

The suite has 47 XCTest tests. The central one is a property test over 300 seeded random sessions (random scripts; engine chains that crash on feed, fail to start, fail on finish or stay healthy; random finalization lags, replay windows, pre-rolls and chunk sizes). For every run it checks: all audio settled, no duplicated or out-of-order word, no invented word, no straddle drop, and every script word outside a declared gap present. It also asserts the generator actually reached failover, de-duplication, eviction loss, budget stops, "no engine left" stops and recovered sessions many times, so it cannot pass by never exercising them. Hangs, timeouts on each call, cancellation during a hung call, `finish()` racing `start()`, and a producer outrunning a stuck engine have dedicated tests with controlled timing. One hang test deliberately uses the real `Task.sleep` timer (no injected sleeper): on CI's Xcode 26.6 toolchain (Swift 6.3.3) it caught a runtime abort ("freed pointer was not the last allocation") when the default timer was a closure literal in an initializer's default argument; the timer is now built in the initializer body, and that test keeps it honest. A naive merge of a real crash is fed to the auditor and must be flagged, so the de-duplication test is not passing against a checker that sees nothing.

Run it locally:

```sh
swift test
python3 scripts/mutation-test.py   # builds and tests every mutant; several minutes
```

## Use it

```swift
.package(url: "https://github.com/rajatslakhina/speech-failover-kit.git", from: "1.0.0")
```

Products: `SpeechFailover` (core, no UI) and `SpeechFailoverUI` (SwiftUI views).

## License

MIT
