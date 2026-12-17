# SpeechFailover

**Hot failover for on-device speech recognition. When the engine transcribing a dictation crashes or hangs, another one takes over mid-sentence. It re-hears whatever the failed engine had not finalized, never writes the same audio into the transcript twice, and marks any audio it could not recover as lost in the transcript instead of skipping it.**

Engine-agnostic Swift 6 package: it ships the failover core, a deterministic scripted engine and SwiftUI views, not adapters for real recognisers (see [Honest limits](#honest-limits) and the [adapter sketch](#what-an-adapter-looks-like)).

**Demo app:** [speech-failover-demo-app](https://github.com/rajatslakhina/speech-failover-demo-app), five reproducible failure scenarios on the iOS Simulator. Below, the large model hangs, the deadline fires, and 0.85 s it had not finalized has already left the replay buffer, so it is declared lost (red) instead of silently skipped:

<img src="https://raw.githubusercontent.com/rajatslakhina/speech-failover-demo-app/v1.0.0/Demo/Screenshots/hang.png" width="320" alt="Demo app after a hang: 15 words transcribed, 0.85 s declared lost, one engine switch">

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
- The two engines never agree on word boundaries to the frame, so "already transcribed" cannot be decided by an exact match.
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

**One number settles everything: the watermark.** Engines report two kinds of events, as Apple's `SpeechAnalyzer` does: a *volatile* hypothesis that may still change, and *finalized* words plus a promise, `through`, that all audio before that frame is final (including silence that produced no words). The ledger keeps a watermark: everything before it is settled, either by an engine's finalized promise or by a declared gap. Everything after it is not.

**Failover rewinds to the watermark.** When an engine throws, or a call runs past its deadline, the session asks the router for the next eligible engine and replays the buffered audio from the watermark, minus a short pre-roll (default 0.5 s at 16 kHz), so the new engine starts with acoustic context instead of cold at a word boundary. Replay is whole buffered chunks, so the engine can hear a little more than the pre-roll; the failover record states exactly where it started.

**The seam rule decides what a replacement's words mean.** Applied to each finalized word in start order:

1. It starts at or after the watermark: **accepted**.
2. It lies wholly behind the watermark: audio already settled, heard again in the replay. **Dropped** (`droppedDuplicates`), or `droppedInsideGaps` if it touches audio already declared lost.
3. It **crosses** the watermark. If it overlaps the last transcribed word by at most `seamToleranceFrames` (default 50 ms), it is a new word whose boundary this engine simply places a little earlier: **accepted**, its start clamped to the end of that word so no audio is covered twice (`acceptedAcrossSeam`). If it overlaps by more, it is that word heard again with different boundaries, or merged with what follows: **dropped** (`droppedStraddling`), and the audio from the watermark to its end is **declared lost**, so whatever else it contained is never silently missing.

Every dropped word therefore either repeats audio already in the transcript or lies in audio declared lost.

**A worked failover** (the demo's Crash scenario, 16 kHz, 0.1 s chunks): the large model has heard 3.0 s and, with its 1.2 s finalization lag, has promised everything before 1.65 s. The chunk 3.0–3.1 s crashes it. The router picks the system recogniser; the session rewinds to 1.65 s − 0.5 s pre-roll and replays whole chunks from 1.10 s. The system recogniser re-recognises "going" (1.20–1.55 s), which lies behind the watermark and is dropped; everything from "while" (1.65 s) on is new. Result: 17 words, 1 engine switch, 1 re-heard word dropped, 0.00 s lost.

**Loss is declared, not skipped.** If the replay buffer no longer holds audio the failed engine had not finalized, `[watermark, oldest buffered frame)` becomes a declared gap and the failover record says so. The same happens when a producer outruns a stuck engine and audio is evicted before anyone heard it (`overruns`), when the failover budget runs out, on `cancel()`, at a seam drop, and for anything the last engine declines to finalize at `finish()`. `finish()` closes the books: afterwards `watermark == audioEnd` (`isFullyAccounted`). That is a postcondition the session establishes by construction, not a detector: it proves nothing is left *unaccounted*, and the declared gaps say how much was lost.

**Every engine call has a deadline.** A hung engine is the failure mode that wrecks dictation UX, because nothing throws. `feed` and `finish` race `callTimeout`; `makeStream` races `startTimeout`, which is separate because starting an engine can mean loading a model. The loser is cancelled, and the abandoned stream's `cancel()` is called so it can release its model. The timer is injectable, so the tests fire it at the moment a test engine starts hanging rather than waiting on wall-clock time.

**Stale results are fenced.** Each stream has an epoch. After every `await` on an engine call the session checks the epoch is unchanged before applying the result, so a late answer from a stream that was replaced or cancelled is discarded.

**Routing is pure.** `EngineRouter` filters the caller's priority list by locale, installed model asset, resident memory and thermal state, and by each engine's failure allowance (`failuresPerEngine`). It never reorders: product intent (prefer the private on-device model) belongs to the app; the router only enforces what the device can run right now. It re-reads `DeviceConditions` at every failover, so an engine skipped for heat at the start can be chosen later.

### Types

| Type | Role |
|---|---|
| `TranscriptionSession` (actor) | Owns the buffer, the current stream, the ledger and the failover loop. `start`, `ingest`, `finish`, `cancel`, `snapshot`. |
| `TranscriptionEngine`, `RecognitionStream` | The port a real engine adapter implements (`makeStream`; `feed`, `finish`, `cancel`). |
| `AudioRingBuffer` | Bounded replay window; evicts whole chunks in O(1) amortised; binary-searched reads. |
| `TranscriptLedger` | The watermark and seam rules, gap declaration, drop counters, clamping of over-claiming engines. |
| `EngineRouter` | Pure eligibility filter with a typed reason for every rejection. |
| `FailoverPolicy` | `maxFailovers`, `failuresPerEngine`, `callTimeout`, `startTimeout`, `replayBufferFrames`, `replayPrerollFrames`, `seamToleranceFrames`. |
| `TranscriptAuditor` | Re-checks any transcript's structure (order, overlap, bounds, gap disjointness, settlement), from a snapshot or from raw tokens and gaps. |
| `ScriptedEngine` | Deterministic engine for tests and demos, with crash, hang, start and finish faults. |
| `SpeechFailoverUI` | `TranscriptTimelineView`, `TranscriptTextView` and `FailoverPlaygroundView`, used by the demo app. |

## Trade-offs and rejected alternatives

- **Rejected: dedupe by text.** Matching "the" against "the" across engines fails exactly when it matters: repeated words, different casing and punctuation between engines, homophones. Time ranges are the only identity two engines share.
- **A tolerance, not exact boundaries.** Requiring a replacement's word to start at or after the watermark would drop a real word whenever the new engine places its start a few milliseconds earlier, which honest engines do all the time. The tolerance accepts that case; anything that overlaps a transcribed word by more is treated as a repeat and its tail declared lost. The cost: a genuinely new word that overlaps the previous word by more than the tolerance is declared lost rather than kept. Set the tolerance below your shortest word and above your engines' boundary disagreement.
- **Clamp, don't trim text.** An accepted seam word keeps its text and has its start moved to the end of the previous word, so the transcript never covers the same audio twice.
- **Rejected: restart recognition "from now".** Simple, and it silently loses the whole finalization lag on every failure; the slower an engine finalizes, the more each failover drops.
- **Rejected: run two engines in parallel and merge.** It removes the seam but doubles memory and power for the whole session on a phone, to protect against a rare event. Replay pays only when a failure happens.
- **Bounded buffer instead of keeping all audio.** Memory is bounded by `replayBufferFrames` (10 s of 16 kHz mono `Float` samples is 640 KB). The cost is that a failover after a long unfinalized stretch declares loss; size the buffer above your slowest engine's finalization lag plus the pre-roll.
- **One watermark, no gaps ahead of it.** When a stuck engine is outrun and audio is evicted before it heard it, the gap is declared from the watermark, so audio the engine heard but had not finalized is declared lost with it. Keeping gaps ahead of the watermark would save those words at the cost of a much harder invariant; overruns only happen to producers that do not await `ingest`.
- **Failure budget per session.** Without `maxFailovers`, a device that cannot run any engine cycles forever. With it, the session stops and declares the rest lost: a bounded, explained failure.
- **Pull-style `feed` returning events, and a polled `snapshot`.** Real recognisers are push-based; an adapter buffers their callbacks between `feed` calls. Pull keeps the ordering argument simple: one task calls the engine at a time. For the same reason the session exposes `snapshot` to poll (the demo reads it after every chunk) rather than a stream of events; a bounded latest-value stream is a natural addition.

## What an adapter looks like

Not part of the package and not compiled here; a sketch of where each piece of an Apple `SpeechAnalyzer` session (iOS 26+) would map:

```swift
// makeStream: create SpeechTranscriber(locale:…, reportingOptions: [.volatileResults],
//   attributeOptions: [.audioTimeRange]) and a SpeechAnalyzer over an AsyncStream<AnalyzerInput>.
// feed(chunk):  yield the chunk's PCM as AnalyzerInput; drain the results received so far:
//   - non-final results                        -> .volatile(words)
//   - final results                            -> words for .finalized, ranges from audioTimeRange
//   - a `through` that never lands mid-word    -> see below
// finish():     finalize through the end of input, drain the last results, return .finalized.
// cancel():     cancel the analysis and release the model.
```

`SpeechAnalyzer.volatileRange` is documented as the range whose results may still change, so its start is the natural candidate for `through`. Verify that it never lands inside a word, or snap it back to the end of the last final word; if it does land mid-word, the seam rule still keeps the transcript honest, but may declare a short loss. Convert `CMTime` to frames at the session's sample rate.

## Honest limits

- **No real engine adapters ship here.** The demo and tests use `ScriptedEngine`. A `SpeechAnalyzer` adapter (sketched above) or an open-model runtime adapter is the next thing to build.
- **The seam rule decides "repeat or new word" by overlap with the last transcribed word.** A new word overlapping it by more than `seamToleranceFrames`, or a replacement that merges a transcribed word with the next one, ends in a declared loss rather than a kept word.
- **Timeouts need cooperative cancellation.** An engine call that ignores task cancellation cannot be abandoned: the deadline fires, but the session still waits for the call to return (and then uses a value it returns). The injected `sleep` must also throw promptly when cancelled.
- **A replacement's model load blocks an awaiting producer** for up to `startTimeout` (15 s by default). Audio piles up upstream meanwhile (an `AsyncStream` buffers without limit by default) or is dropped where the session cannot see it. Adapters should stamp chunks with their capture positions, so a dropped stretch arrives as a discontinuity.
- **Discontinuities are treated as audio.** A source that skips frames produces a jump; if that stretch ends up unsettled, it is counted in the lost seconds although nothing was ever captured there (`sourceDiscontinuities` counts the jumps).
- **Word timing must be engine-consistent.** The watermark rule assumes engines report word ranges on the same audio clock. An engine with a constant offset needs an adapter that corrects it.
- **`ingest` gives backpressure only to a producer that awaits it.** A producer that does not await can outrun a stuck engine; that audio is declared lost (`overruns`).
- **Platforms:** iOS 17 and macOS 14, the two CI builds. Swift 6 tools and language mode.

## Verification

CI (`.github/workflows/ci.yml`, GitHub's `macos-26` runners, Xcode 26.6 / Swift 6.3.3) runs on pushes to `main` and on pull requests:

- `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors` on macOS.
- A **mutation check** (`scripts/mutation-test.py`): 41 deliberate bugs in the core (no de-duplication, no replay, pre-roll ignored, seam words dropped silently or appended twice, evicted audio skipped silently, no timeouts, start and feed timeouts swapped, late answers applied after cancel, unbounded buffer, budget not enforced, auditor blind to duplicates, …). Each must make the test suite fail, or the job fails. The script refuses to run on uncommitted sources, so its output names the commit it tested.
- `xcodebuild build` of both modules for the iOS Simulator, warnings as errors.

What the 59 XCTest tests cover:

- **A property test over 500 seeded random sessions:** random sentences; engine chains that crash on feed, fail to start, fail on finish or stay healthy, each placing word boundaries up to 100 frames away from the others; random finalization lags, replay windows, pre-rolls and chunk sizes. Every run must settle all audio, pass the auditor, contain no invented or misplaced word, contain no word twice, and contain every word that does not touch a declared gap. It also asserts the generator reached failover, de-duplication, seam acceptance, eviction loss, budget stops, "no engine left" and recovered sessions many times, so it cannot pass by never exercising them.
- **Dedicated tests with controlled timing:** hangs and timeouts on each call (and that start and feed use their own timeouts), cancellation during a hung call and during a hung finish, a late answer after cancel, `finish()` racing `start()`, a producer outrunning a stuck engine, re-read device conditions, boundary disagreement and merged words at the seam.
- **A check on the checker:** a naive merge of a real crash is fed to the auditor and must be flagged, so the de-duplication tests are not passing against a checker that sees nothing.

Run it locally:

```sh
swift test
python3 scripts/mutation-test.py   # builds and tests every mutant; several minutes
```

<sub>Toolchain note: the default deadline timer is built in the initializer from a static method. Written as a closure literal in an initializer default argument, it aborted at runtime under Swift 6.3.3 (Xcode 26.6) with "freed pointer was not the last allocation" (backtrace in [this diagnostic run](https://github.com/rajatslakhina/speech-failover-kit/actions/runs/50037186194)); Swift 6.4.4 and Linux Swift 6.2 did not reproduce it. One hang test deliberately uses the real timer, so CI keeps exercising that path.</sub>

## Use it

```swift
.package(url: "https://github.com/rajatslakhina/speech-failover-kit.git", from: "1.1.0")
```

Products: `SpeechFailover` (core, no UI) and `SpeechFailoverUI` (SwiftUI views).

## License

MIT
