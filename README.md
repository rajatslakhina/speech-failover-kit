# SpeechFailover

**Hot failover for on-device speech recognition: when the engine transcribing a dictation crashes or hangs, another one takes over mid-sentence without losing a word or writing one twice — and when audio really is lost, the transcript says so.**

Demo app: (added after the companion repo is pushed — see below)

```swift
let session = try TranscriptionSession(
    engines: [largeLocalModel, systemRecognizer, compactModel], // priority order
    locale: "en-US",
    policy: FailoverPolicy(maxFailovers: 3, callTimeout: .seconds(2)),
    conditions: { currentDeviceConditions() })                  // memory, thermal, installed models
await session.start()
for try await chunk in microphone { try await session.ingest(chunk) }
let transcript = await session.finish()
assert(transcript.isFullyAccounted) // every frame: finalized by an engine, or declared lost
```

## Why this matters

An iOS app that does speech-to-text on device no longer has one engine. It has a system recogniser, an open model it downloaded, perhaps a smaller model for older phones, and a server for when none of those fit. The usual design picks one per session and hopes. When that engine dies 40 seconds into a dictation (memory pressure kills the model, a thermal event, a bug in a C++ runtime) the app either throws the dictation away or restarts recognition from "now" and quietly drops the half-sentence the old engine had heard but not yet finalized.

Switching engines is the easy part. The hard part is the **seam**:

- The old engine had *heard* audio it had not *finalized*. Streaming recognisers finalize with a lag (they wait for right-hand context), so at the moment of failure there are typically one or more seconds of audio that only the dead engine knew about.
- If the new engine re-hears too little, words fall into the seam and vanish without trace.
- If it re-hears too much, it re-recognises words already in the transcript, and they appear twice.
- If the audio it needs is no longer in memory, the honest answer is "this part is lost", and nothing in a typical pipeline can even express that.

This package makes the seam a contract you can test.

## The design

```
 mic ─▶ AudioRingBuffer ─▶ current RecognitionStream ─▶ TranscriptLedger ─▶ SessionSnapshot
          (bounded,          (one at a time;              (watermark rule)     (+ TranscriptAuditor)
           replayable)        every call has a deadline)
                 ▲                      │ throws / times out
                 │                      ▼
                 └──── rewind ◀── EngineRouter (locale, model installed, memory, thermal, failure allowance)
```

**One number settles everything: the watermark.** Engines report two kinds of events, as `SpeechAnalyzer`-style recognisers already do: a *volatile* hypothesis that may still change, and *finalized* words plus a promise, `through`, that all audio before that frame is final (including silence that produced no words). The ledger keeps a watermark: everything before it is settled, either by an engine's finalized promise or by a declared gap. Everything after it is not.

**Failover rewinds to the watermark.** When an engine throws, or any call runs past `callTimeout`, the session asks the router for the next eligible engine and replays the buffered audio from the watermark, minus a short pre-roll (default 0.5 s at 16 kHz) so the new engine starts with acoustic context instead of cold at a word boundary.

**One rule removes duplicates: a finalized word is accepted only if it starts at or after the watermark.** Words the new engine re-recognises in the pre-roll start behind the watermark and are dropped and counted (`droppedBehindWatermark`), never appended twice. The same rule rejects an engine that finalizes out of order.

**Loss is declared, never silent.** If the replay buffer no longer holds audio the failed engine had not finalized, `[watermark, oldest buffered frame)` becomes a declared gap and the failover record says so. The same happens when a producer outruns a stuck engine and audio is evicted before anyone heard it (`overruns`), when the failover budget runs out, and for anything the last engine declines to finalize at `finish()`. After `finish()`, `isFullyAccounted` is the session's checkable guarantee: `watermark == audioEnd`.

**Every engine call has a deadline.** A hung engine is the failure mode that wrecks dictation UX, because nothing throws. Each `makeStream`, `feed` and `finish` races a timer in a task group; the loser is cancelled. The timer is injectable, so the tests fire it deterministically instead of sleeping.

**Routing is pure.** `EngineRouter` filters the caller's priority list by locale, installed model asset, resident memory and thermal state, and by each engine's failure allowance (`failuresPerEngine`). It never reorders: product intent (prefer the private on-device model) belongs to the app; the router only enforces what the device can run right now. It re-reads `DeviceConditions` at every failover, so an engine skipped for heat at the start can be chosen later.

### Types

| Type | Role |
|---|---|
| `TranscriptionSession` (actor) | Owns the buffer, the current stream, the ledger and the failover loop. |
| `TranscriptionEngine`, `RecognitionStream` | The port a real engine adapter implements. |
| `AudioRingBuffer` | Bounded replay window; evicts whole chunks, O(1) amortised; binary-searched reads. |
| `TranscriptLedger` | The watermark rule, gap declaration, clamping of over-claiming engines. |
| `EngineRouter` | Pure eligibility filter with a typed reason for every rejection. |
| `FailoverPolicy` | `maxFailovers`, `failuresPerEngine`, `callTimeout`, `replayBufferFrames`, `replayPrerollFrames`. |
| `TranscriptAuditor` | Re-derives the invariants from any transcript, trusting nothing. |
| `ScriptedEngine` | Deterministic engine for tests and demos, with crash, hang, start and finish faults. |
| `SpeechFailoverUI` | `TranscriptTimelineView`, `TranscriptTextView` and `FailoverPlaygroundView`, used by the demo app. |

## Trade-offs and rejected alternatives

- **Drop, don't trim, a word that straddles the watermark.** A word that began in settled audio is dropped whole. Trimming text to a time boundary is not meaningful, and keeping it would risk a duplicate. A dropped word is counted; a duplicated word is invisible.
- **Rejected: dedupe by text.** Matching "the" against "the" across engines fails exactly when it matters: repeated words, different casing and punctuation between engines, homophones. Time ranges are the only identity two engines share.
- **Rejected: restart recognition "from now".** Simple, and it silently loses the finalization lag on every failure — seconds per failover for large models.
- **Rejected: run two engines in parallel and merge.** It removes the seam but doubles memory and power for the whole session on a phone, to protect against a rare event. Replay pays only when a failure happens.
- **Bounded buffer instead of keeping all audio.** Memory is bounded by `replayBufferFrames` (10 s of 16 kHz mono Float32 is about 640 KB). The cost is that a failover after a long unfinalized stretch declares loss; size the buffer above your slowest engine's finalization lag plus pre-roll.
- **Failure budget per session.** Without `maxFailovers`, a device that cannot run any engine (no memory, every model crashing on this audio) cycles forever. With it, the session stops and declares the rest lost — a bounded, explained failure.
- **Pull-style `feed` returning events.** Real recognisers are push-based; an adapter buffers their callbacks between `feed` calls. Pull keeps the session's ordering argument simple: one task calls the engine at a time.

## Honest limits

- **No real engine adapters ship here.** The demo and tests use `ScriptedEngine`. An adapter for Apple's `SpeechAnalyzer` or for an open model runtime implements `TranscriptionEngine`/`RecognitionStream`; it is the next thing to build, and it is where the `through` promise must be derived from each engine's own finalization signal.
- **Timeouts need cooperative cancellation.** An engine call that ignores task cancellation cannot be abandoned: the deadline fires but the session still waits for the call to return. Wrap such engines so their calls honour cancellation.
- **Word timing must be engine-consistent.** The watermark rule assumes engines report word ranges on the same audio clock. An engine with a constant offset needs an adapter that corrects it.
- **Duplicate-free is per word range.** If a replacement engine segments a phrase differently (one word where the old engine heard two), the part behind the watermark is dropped and the rest kept; text across the seam can be imperfect even though no audio is transcribed twice.
- **`ingest` gives backpressure only to a producer that awaits it.** A producer that does not await can outrun a stuck engine; that audio is declared lost (`overruns`), never silently skipped.
- **Platforms:** iOS 17 and macOS 14, the two CI builds.

## Verification

CI runs on every push (`.github/workflows/ci.yml`, macOS 26 runners):

1. `swift build -Xswiftc -warnings-as-errors` and `swift test -Xswiftc -warnings-as-errors` on macOS.
2. A **mutation check** (`scripts/mutation-test.py`): 23 deliberate bugs in the core (no de-duplication, no replay, pre-roll ignored, evicted audio skipped silently, no timeouts, unbounded buffer, budget not enforced, auditor blind to duplicates, …). Each must make the test suite fail, or the job fails.
3. `xcodebuild build` of both modules for the iOS Simulator with warnings as errors.

The suite has 35 XCTest tests. The central one is a property test over 300 seeded random sessions (random scripts, engine chains, faults, finalization lags, replay windows, pre-rolls and chunk sizes) that checks, for every run: all audio settled, no duplicated or out-of-order word, no invented word, and every script word outside a declared gap present. It also asserts the generator actually reached failover, de-duplication, eviction loss, budget stops and recovered sessions many times, so it cannot pass by never exercising them. Separately, a naive merge of the same crash is fed to the auditor and must be flagged, so the de-duplication test is not passing against a checker that sees nothing.

The demo app's verification is described in its own README.

## Use it

```swift
.package(url: "https://github.com/rajatslakhina/speech-failover-kit.git", from: "1.0.0")
```

Products: `SpeechFailover` (core, no UI) and `SpeechFailoverUI` (SwiftUI views).

## License

MIT
