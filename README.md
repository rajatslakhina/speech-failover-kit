# SpeechFailover

**Hot failover for on-device speech recognition. When the engine transcribing a dictation crashes or hangs, another one takes over mid-sentence. It re-hears whatever the failed engine had not finalized, never writes the same audio into the transcript twice, and marks any audio it could not recover as lost in the transcript instead of skipping it.**

Engine-agnostic Swift 6 package: it ships the failover core, a deterministic scripted engine and SwiftUI views, not adapters for real recognisers (see [Honest limits](#honest-limits) and the [adapter sketch](#what-an-adapter-looks-like)).

**Demo app:** [speech-failover-demo-app](https://github.com/rajatslakhina/speech-failover-demo-app): six reproducible failure scenarios and a healthy baseline on the iOS Simulator. Below, the large model hangs, the deadline fires, and 0.85 s it had not finalized has already left the replay buffer, so it is declared lost (red) instead of silently skipped:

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
          (bounded,          (one call in flight;         (watermark rule)     (+ TranscriptAuditor)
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
3. It **crosses** the watermark. Its overlap with the last transcribed word decides what it is; the allowance is `min(seamToleranceFrames, half that word's length)` (default tolerance 50 ms).
   - **Overlap within the allowance: a new word** whose start this engine places a little earlier. Accepted, its start clamped to the end of that word so no audio is covered twice (`acceptedAcrossSeam`). The half-length cap keeps a re-heard word from passing as new, however short (given sensible sizing, see the trade-offs).
   - **More overlap, short tail: a repeat.** The same word heard again with a slightly later end; if its part past the watermark is no longer than the tolerance, it is simply dropped (`droppedDuplicates`).
   - **More overlap, longer tail: a repeat that ran on.** The same word heard again, perhaps merged with what follows. Dropped, and the audio from the watermark to its end is **declared lost** (`droppedStraddling`), so whatever else it contained is never silently missing.

Every dropped word therefore either repeats audio already in the transcript or lies in audio declared lost, apart from a tail no longer than the tolerance (shorter than any word, if you size it as below) and words rejected as malformed (`droppedMalformed`).

**A worked failover** (the demo's Crash scenario, 16 kHz, 0.1 s chunks): the large model has heard 3.0 s and, with its 1.2 s finalization lag, has promised everything before 1.65 s. The chunk 3.0–3.1 s crashes it. The router picks the system recogniser; the session rewinds to 1.65 s − 0.5 s pre-roll and replays whole chunks from 1.10 s. The system recogniser re-recognises "going" (1.20–1.55 s), which lies behind the watermark and is dropped; everything from "while" (1.65 s) on is new. Result: 17 words, 1 engine switch, 1 re-heard word dropped, 0.00 s lost.

**Loss is declared, not skipped.** If the replay buffer no longer holds audio the failed engine had not finalized, `[watermark, oldest buffered frame)` becomes a declared gap and the failover record says so. The same happens when a producer outruns a stuck engine and audio is evicted before anyone heard it (`overruns`), when the failover budget runs out, on `cancel()`, at a seam drop, and for anything the last engine declines to finalize at `finish()`. `finish()` closes the books: afterwards `watermark == audioEnd` (`isFullyAccounted`). That is a postcondition the session establishes by construction, not a detector: it proves nothing is left *unaccounted*, and the declared gaps say how much was lost.

**Every engine call has a deadline, and a missed deadline abandons the call.** A hung engine is the failure mode that wrecks dictation UX, because nothing throws, and a stuck native runtime may not honour task cancellation either. `feed` and `finish` race `callTimeout`; `makeStream` races `startTimeout`, which is separate because starting an engine can mean loading a model. Whichever finishes first wins and the session moves on at once: the losing call is cancelled and abandoned, its answer discarded if it ever comes, and the abandoned stream's `cancel()` is called so it can release its model (including a stream that finishes starting after its deadline). The timer is injectable, so the tests fire it at the moment a test engine starts hanging rather than waiting on wall-clock time.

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
- **A tolerance, not exact boundaries.** Requiring a replacement's word to start at or after the watermark would drop a real word whenever the new engine places its start a few milliseconds earlier, which honest engines do all the time. The tolerance accepts that case; anything that overlaps a transcribed word by more is treated as a repeat. The cost: a genuinely new word that overlaps the previous word by more than the allowance ends in a declared loss rather than being kept. Size it so that the tolerance is above your engines' boundary disagreement and tolerance + disagreement stays below your shortest word.
- **Abandon a stuck call rather than wait for it.** Waiting would keep "one engine call at a time" literally true, but a native deadlock would then wedge the whole session. Abandoning keeps the session moving; the price is that a stuck call can keep running (and holding memory) in the background until it returns or its engine honours `cancel()`.
- **Clamp, don't trim text.** An accepted seam word keeps its text and has its start moved to the end of the previous word, so the transcript never covers the same audio twice.
- **Rejected: restart recognition "from now".** Simple, and it silently loses the whole finalization lag on every failure; the slower an engine finalizes, the more each failover drops.
- **Rejected: run two engines in parallel and merge.** It removes the seam but doubles memory and power for the whole session on a phone, to protect against a rare event. Replay pays only when a failure happens.
- **Bounded buffer instead of keeping all audio.** Memory is bounded by `replayBufferFrames` (10 s of 16 kHz mono `Float` samples is 640 KB). The cost is that a failover after a long unfinalized stretch declares loss; size the buffer above your slowest engine's finalization lag plus the pre-roll.
- **One watermark, no gaps ahead of it.** When a stuck engine is outrun and audio is evicted before it heard it, the gap is declared from the watermark, so audio the engine heard but had not finalized is declared lost with it. Keeping gaps ahead of the watermark would save those words at the cost of a much harder invariant; overruns happen only to producers that do not await `ingest`, or that ingest more than the buffer holds before `start()`.
- **Failure budget per session.** Without `maxFailovers`, a device that cannot run any engine cycles forever. With it, the session stops and declares the rest lost: a bounded, explained failure.
- **Pull-style `feed` returning events, and a polled `snapshot`.** Real recognisers are push-based; an adapter buffers their callbacks between `feed` calls. Pull keeps the ordering argument simple: the live stream never has two calls in flight (an abandoned call may still be running in the background). For the same reason the session exposes `snapshot` to poll (the demo reads it after every chunk) rather than a stream of events; a bounded latest-value stream is a natural addition.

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
- **The seam rule decides "repeat or new word" by overlap with the last transcribed word.** A new word overlapping it by more than the seam allowance (`min(seamToleranceFrames, half the previous word)`), or a replacement that merges a transcribed word with the next one, ends in a declared loss rather than a kept word.
- **An abandoned call is not killed.** A call that misses its deadline is cancelled and abandoned, but if the engine ignores cancellation it keeps running, and holding whatever it holds, until it returns. The session never waits for it and discards anything it returns. Adapters must therefore tolerate `cancel()` arriving while a `feed` or `finish` is still in flight, and (with `failuresPerEngine` above 1) being asked for a new stream while the abandoned one is still stuck.
- **A crossing word that overlaps no transcribed word is kept however far behind the watermark it starts.** The allowance bounds overlap with the previous word, not distance behind the watermark, so such a word may cover audio the previous engine had promised was silence.
- **A short tail after a repeated seam word is not declared lost.** Up to `seamToleranceFrames` of audio after a repeated word at the seam is treated as part of the repeat. Sized as above, that is shorter than any word.
- **A replacement's model load blocks an awaiting producer** for up to `startTimeout` (15 s by default). Audio piles up upstream meanwhile (an `AsyncStream` buffers without limit by default) or is dropped where the session cannot see it. Adapters should stamp chunks with their capture positions, so a dropped stretch arrives as a discontinuity.
- **Discontinuities are treated as audio.** A source that skips frames produces a jump; if that stretch ends up unsettled, it is counted in the lost seconds although nothing was ever captured there (`sourceDiscontinuities` counts the jumps).
- **Snapshots copy the transcript.** `snapshot` returns the whole transcript; a snapshot held while the session appends makes the next append copy it. Poll at UI rate, not per word, for long dictations.
- **Word timing must be engine-consistent.** The watermark rule assumes engines report word ranges on the same audio clock. An engine with a constant offset needs an adapter that corrects it.
- **`ingest` gives backpressure only to a producer that awaits it.** A producer that does not await can outrun a stuck engine, or a replacement that is still starting; audio evicted before any engine heard it is declared lost and counted in `overruns`. Audio ingested before `start()` is only buffered (no backpressure yet), so whatever the buffer cannot hold by then is evicted unheard and counted the same way.
- **Platforms:** iOS 17 and macOS 14, the two CI builds. Swift 6 tools and language mode.

## Verification

CI (`.github/workflows/ci.yml`) runs on pushes to `main` and on pull requests, on GitHub's `macos-26` runners with the runner's default Xcode (26.6 with Swift 6.3.3 in the runs so far), one job after another:

- `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors` on macOS.
- `xcodebuild build` of both modules for the iOS Simulator, warnings as errors.
- A **mutation check** (`scripts/mutation-test.py`): 55 deliberate bugs in the core (no de-duplication, no replay, pre-roll ignored, seam words dropped silently or written twice, no or a wrong half-length cap, off-by-ones at the tolerance and tail boundaries, a late-started stream never cancelled, a cancelled start recorded as a failure, a failure left unrecorded when cancel() interrupts its replacement, a source discontinuity treated as an overrun, eviction during a replacement's start not counted as an overrun, heard replay audio or a skipped stretch counted as one, evicted audio skipped silently, no timeouts, start using the feed timeout, cancel() unable to interrupt a finish, unbounded buffer, budget not enforced, auditor blind to duplicates, …). Each must make the test suite fail, or the job fails. The script refuses to run on uncommitted sources, so its output names the commit it tested.

What the 74 XCTest tests cover:

- **A property test over 500 seeded random sessions:** random sentences; engine chains that crash on feed, fail to start, fail on finish or stay healthy, where about half the engines place every word boundary up to ±100 frames from the sentence's (so two engines can differ by up to 200); random finalization lags, replay windows, pre-rolls and chunk sizes. Every run must settle all audio, pass the auditor, contain no invented or misplaced word, contain no word twice, and contain every word that does not touch a declared gap. It also asserts the generator reached failover, de-duplication, seam acceptance, eviction loss, budget stops, "no engine left" and recovered sessions many times, so it cannot pass by never exercising them. (Its words are at least 600 frames long and its tolerance is 250, so it cannot itself produce a seam drop or a short re-heard word; dedicated tests cover those.)
- **Dedicated tests with controlled timing:** hangs and timeouts on each call (and that start and feed use their own timeouts), an engine that ignores cancellation being abandoned, a stream that finishes starting after its deadline being cancelled, cancellation during a hung call, during a hung finish and while an engine is starting, a stuck call's late answer changing nothing, `finish()` racing `start()`, a producer outrunning a stuck engine or a replacement that is still starting, a source that skips audio, re-read device conditions, and the seam: boundary disagreement, overlap at and one frame past the tolerance, the half-length cap at exactly half, the repeat-tail boundary, a short re-heard word, merged words.
- **A check on the checker:** a naive merge of a real crash is fed to the auditor and must be flagged, so the de-duplication tests are not passing against a checker that sees nothing.

Run it locally:

```sh
swift test
python3 scripts/mutation-test.py   # builds and tests all 55 mutants, one at a time (slow: the CI job allows 150 minutes)
```

<sub>Toolchain note: the default deadline timer is built in the initializer from a static method. Written as a closure literal in an initializer default argument, it aborted at runtime under Swift 6.3.3 (Xcode 26.6) with "freed pointer was not the last allocation" (backtrace in [this diagnostic run](https://github.com/rajatslakhina/speech-failover-kit/actions/runs/50037186194)); Swift 6.4.4 and Linux Swift 6.2 did not reproduce it. One hang test deliberately uses the real timer, so CI keeps exercising that path.</sub>

## Use it

```swift
.package(url: "https://github.com/rajatslakhina/speech-failover-kit.git", from: "1.1.9")
```

Products: `SpeechFailover` (core, no UI) and `SpeechFailoverUI` (SwiftUI views).

## License

MIT
