import XCTest
@testable import SpeechFailover

final class TranscriptionSessionTests: XCTestCase {
    private func run(_ session: TranscriptionSession, chunk: Int64 = 500, to end: Int64 = sentenceEnd) async throws -> SessionSnapshot {
        await session.start()
        try await feed(session, to: end, chunk: chunk)
        return await session.finish()
    }

    func testHealthyEngineTranscribesEverythingWithNoGapsOrFailovers() async throws {
        let snapshot = try await run(makeSession([engine("primary")]))
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertEqual(snapshot.state, .finished("primary"))
        XCTAssertTrue(snapshot.isFullyAccounted)
        XCTAssertEqual(snapshot.gaps, [])
        XCTAssertEqual(snapshot.failovers, [])
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
    }

    /// The headline property: the primary crashes mid-sentence, the fallback replays the audio the
    /// primary never finalized, re-recognises at least one word the primary did finalize, and the
    /// ledger drops that duplicate. The transcript is the sentence, once.
    func testCrashMidSentenceFailsOverWithReplayAndNoDuplicates() async throws {
        let session = try makeSession([
            engine("primary", lag: 500, faults: [.throwsOnFeed(atFrame: 6000)]),
            engine("fallback"),
        ])
        let snapshot = try await run(session, chunk: 3000)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertEqual(snapshot.finalized.first?.engine, "primary")
        XCTAssertEqual(snapshot.finalized.last?.engine, "fallback")
        XCTAssertGreaterThan(snapshot.droppedDuplicates, 0, "the replay must actually have re-recognised a finalized word")
        XCTAssertEqual(snapshot.droppedStraddling, 0)
        XCTAssertEqual(snapshot.gaps, [])
        XCTAssertTrue(snapshot.isFullyAccounted)
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
        guard expectCount(snapshot.failovers, 1) else { return }
        // Primary heard 6000 frames with lag 500, so "keeps" (4750..<5750) was in progress at 5500:
        // its promise stopped at 4750. Replay is whole chunks: the fallback re-hears 3000..<6000.
        XCTAssertEqual(snapshot.failovers[0].outcome, .replacedBy("fallback", replayFrom: 3000, lostToEviction: nil))
        XCTAssertEqual(snapshot.failovers[0].cause.call, .feed)
        XCTAssertEqual(snapshot.failovers[0].cause.during, 6000..<9000, "the chunk being fed when it crashed")
        XCTAssertFalse(snapshot.failovers[0].cause.timedOut)
    }

    /// With a pre-roll the replacement starts hearing before the watermark, so it re-recognises a
    /// word the primary already finalized even with small chunks; the ledger must drop it.
    func testPrerollGivesTheReplacementContextAndItsRepeatsAreDropped() async throws {
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 100_000, replayPrerollFrames: 2000)
        let session = try makeSession([
            engine("primary", lag: 500, faults: [.throwsOnFeed(atFrame: 6000)]),
            engine("fallback"),
        ], policy: policy)
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        // Watermark 4750, pre-roll 2000: replay starts with the chunk 2500..<3000.
        XCTAssertEqual(snapshot.droppedDuplicates, 1, "\"buffer\" (3250..<4250) is heard again in the pre-roll")
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
        guard expectCount(snapshot.failovers, 1) else { return }
        XCTAssertEqual(snapshot.failovers[0].outcome, .replacedBy("fallback", replayFrom: 2500, lostToEviction: nil))
    }

    /// The same crash, merged the naive way (append whatever each engine finalized). The auditor
    /// must reject it; if it did not, the test above would prove nothing about duplicates.
    func testNaiveMergeOfTheSameCrashIsFlaggedAsDuplicatedAudio() async throws {
        let primary = ScriptedStream(id: "primary", words: script(sentence), lag: 500, faults: [])
        let fallback = ScriptedStream(id: "fallback", words: script(sentence), lag: 1500, faults: [])
        var naive: [TranscriptToken] = []
        func collect(_ events: [RecognitionEvent], _ engine: EngineID) {
            for case .finalized(let words, _) in events {
                naive += words.map { TranscriptToken(range: $0.range, text: $0.text, engine: engine) }
            }
        }
        for start in [Int64(0), 3000] { collect(try await primary.feed(AudioChunk(start: start, frameCount: 3000)), "primary") }
        for start in stride(from: Int64(3000), to: sentenceEnd, by: 3000) {
            collect(try await fallback.feed(AudioChunk(start: start, frameCount: min(3000, sentenceEnd - start))), "fallback")
        }
        collect(try await fallback.finish(), "fallback")
        XCTAssertTrue(TranscriptAuditor.audit(tokens: naive, gaps: []).contains { if case .duplicatedAudio = $0 { true } else { false } })
    }

    /// The replay window is smaller than the primary's finalization lag, so part of the unfinalized
    /// audio is already gone when the primary crashes. It must be declared, not skipped.
    func testAudioEvictedBeforeFailoverIsDeclaredLostExactly() async throws {
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 1000, replayPrerollFrames: 0)
        let session = try makeSession([
            engine("primary", lag: 3000, faults: [.throwsOnFeed(atFrame: 9000)]),
            engine("fallback"),
        ], policy: policy)
        let snapshot = try await run(session)
        // Primary finalized through 6000; the buffer holds only 8500..<9500 when it crashes.
        XCTAssertEqual(snapshot.gaps, [6000..<8500])
        XCTAssertEqual(snapshot.lostFrames, 2500)
        XCTAssertEqual(snapshot.overruns, 0, "the primary had heard that audio: a loss at failover, not an overrun")
        var expected = sentence
        expected.removeSubrange(4...5) // "audio" (6250..<7250) and "the" (7750..<8750) overlap the gap
        XCTAssertEqual(snapshot.finalized.map(\.text), expected)
        XCTAssertTrue(snapshot.isFullyAccounted)
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
        guard expectCount(snapshot.failovers, 1) else { return }
        XCTAssertEqual(snapshot.failovers[0].outcome, .replacedBy("fallback", replayFrom: 8500, lostToEviction: 6000..<8500))
    }

    func testHungEngineTimesOutAndFailsOver() async throws {
        let signal = Signal()
        let session = try makeSession(
            [HangingEngine(id: "primary", hangAfter: 7000, signal: signal), engine("fallback")],
            sleep: { _ in try await signal.wait() })
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertTrue(snapshot.isFullyAccounted)
        guard expectCount(snapshot.failovers, 1) else { return }
        XCTAssertTrue(snapshot.failovers[0].cause.timedOut)
        XCTAssertEqual(snapshot.failovers[0].cause.call, .feed)
    }

    func testScriptedHangIsInterruptedByARealTimer() async throws {
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .milliseconds(500), replayBufferFrames: 100_000, replayPrerollFrames: 0)
        let session = try TranscriptionSession(
            engines: [engine("primary", faults: [.hangsOnFeed(atFrame: 7000)]), engine("fallback")],
            locale: "en-US", policy: policy, conditions: { roomyDevice })
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.state, .finished("fallback"))
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertEqual(snapshot.gaps, [])
        XCTAssertEqual(snapshot.failovers.first?.cause.timedOut, true)
    }

    func testEngineThatFailsToStartIsReplacedBeforeAnyAudioIsLost() async throws {
        let session = try makeSession([engine("primary", faults: [.failsToStart]), engine("fallback")])
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        guard expectCount(snapshot.failovers, 1) else { return }
        XCTAssertEqual(snapshot.failovers[0].cause.call, .start)
        XCTAssertEqual(snapshot.failovers[0].outcome, .replacedBy("fallback", replayFrom: 0, lostToEviction: nil))
    }

    func testEngineWithTwoFailuresAllowedIsRestartedOnceThenAbandoned() async throws {
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 2, callTimeout: .seconds(60), replayBufferFrames: 100_000, replayPrerollFrames: 0)
        let session = try makeSession([
            engine("primary", faults: [.throwsOnFeed(atFrame: 6000)]),
            engine("fallback"),
        ], policy: policy)
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        guard expectCount(snapshot.failovers, 2) else { return }
        guard case .replacedBy(let first, _, _) = snapshot.failovers[0].outcome,
              case .replacedBy(let second, _, _) = snapshot.failovers[1].outcome else {
            return XCTFail("both failures should have been replaced")
        }
        XCTAssertEqual(first, "primary")
        XCTAssertEqual(second, "fallback")
        XCTAssertEqual(snapshot.lastRouting?.rejected, [Rejection(engine: "primary", reason: .failedTooOften)])
    }

    func testExhaustedFailoverBudgetStopsRecognitionAndDeclaresTheRestLost() async throws {
        let policy = FailoverPolicy(maxFailovers: 1, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 100_000, replayPrerollFrames: 0)
        let session = try makeSession([
            engine("primary", faults: [.throwsOnFeed(atFrame: 3000)]),
            engine("fallback", faults: [.throwsOnFeed(atFrame: 9000)]),
            engine("never-reached"),
        ], policy: policy)
        await session.start()
        try await feed(session, to: 9500) // the chunk 9000..<9500 crashes the fallback
        let atStop = await session.snapshot
        XCTAssertEqual(atStop.state, .failed(.failoverBudgetExhausted))
        XCTAssertEqual(atStop.watermark, 9500, "stopping must settle the audio already accepted, before finish")
        try await feed(session, from: 9500, to: sentenceEnd)
        let beforeFinish = await session.snapshot
        XCTAssertEqual(beforeFinish.watermark, sentenceEnd, "audio accepted after the stop is declared lost as it arrives")
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.state, .failed(.failoverBudgetExhausted))
        XCTAssertTrue(snapshot.isFullyAccounted)
        XCTAssertEqual(snapshot.gaps.last?.upperBound, sentenceEnd)
        XCTAssertFalse(snapshot.finalized.contains { $0.engine == "never-reached" })
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
        guard expectCount(snapshot.failovers, 2) else { return }
        XCTAssertEqual(snapshot.failovers[1].outcome, .recognitionStopped(.failoverBudgetExhausted))
    }

    func testNoEligibleEngineDeclaresAllAudioLost() async throws {
        let session = try makeSession([engine("primary")], locale: "de-DE")
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.state, .failed(.noEligibleEngine))
        XCTAssertEqual(snapshot.gaps, [0..<sentenceEnd])
        XCTAssertEqual(snapshot.finalized, [])
        XCTAssertEqual(snapshot.failovers, [], "nothing failed; nothing could start")
        XCTAssertEqual(snapshot.lastRouting?.rejected, [Rejection(engine: "primary", reason: .unsupportedLocale)])
        XCTAssertTrue(snapshot.isFullyAccounted)
    }

    func testFinishFailureFailsOverAndTheReplacementFinishes() async throws {
        let session = try makeSession([engine("primary", faults: [.throwsOnFinish]), engine("fallback")])
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertEqual(snapshot.state, .finished("fallback"))
        XCTAssertEqual(snapshot.finalized.last?.engine, "fallback", "the last word was only finalized by the replacement")
        XCTAssertEqual(snapshot.failovers.first?.cause.call, .finish)
        XCTAssertTrue(snapshot.isFullyAccounted)
    }

    func testOverclaimingEngineIsClampedToTheAudioItHeard() async throws {
        let snapshot = try await run(makeSession([OverclaimingEngine()]))
        XCTAssertGreaterThan(snapshot.clampedFinalizations, 0)
        XCTAssertEqual(snapshot.watermark, sentenceEnd)
        XCTAssertEqual(snapshot.gaps, [])
    }

    /// The clamp is to the audio the engine heard, not to the audio the session has buffered: with
    /// 2500 frames buffered and 500 heard, the watermark must stop at 500, so the replacement
    /// replays from 500.
    func testOverclaimIsClampedToHeardAudioNotToBufferedAudio() async throws {
        let gate = Gate()
        let session = try makeSession([GatedOverclaimEngine(gate: gate), engine("fallback")])
        await session.start()
        var producers: [Task<Void, any Error>] = []
        for index in Int64(0)..<5 {
            producers.append(Task { try await session.ingest(AudioChunk(start: index * 500, frameCount: 500)) })
            if index == 0 {
                try await waitUntil { await gate.isWaiting }
            } else {
                try await waitUntil { await session.snapshot.audioEnd == (index + 1) * 500 }
            }
        }
        await gate.open()
        for producer in producers { try await producer.value }
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.clampedFinalizations, 1)
        guard expectCount(snapshot.failovers, 1) else { return }
        XCTAssertEqual(snapshot.failovers[0].outcome, .replacedBy("fallback", replayFrom: 500, lostToEviction: nil))
    }

    /// A producer that does not wait for `ingest` outruns a blocked engine; audio evicted before the
    /// engine heard it must become a declared gap, not a silent hole.
    func testOverrunAudioEvictedBeforeItWasHeardIsDeclaredLost() async throws {
        let gate = Gate()
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 1000, replayPrerollFrames: 0)
        let session = try makeSession([GatedEngine(gate: gate)], policy: policy)
        await session.start()
        var producers: [Task<Void, any Error>] = []
        for index in Int64(0)..<5 {
            producers.append(Task { try await session.ingest(AudioChunk(start: index * 500, frameCount: 500)) })
            if index == 0 {
                try await waitUntil { await gate.isWaiting }
            } else {
                try await waitUntil { await session.snapshot.audioEnd == (index + 1) * 500 }
            }
        }
        await gate.open()
        for producer in producers { try await producer.value }
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.overruns, 1)
        XCTAssertEqual(snapshot.droppedInsideGaps, 1, "\"the\" (250..<1250), finalized after the overrun, lies in the gap")
        // The engine heard 0..<500 ("the" in progress: promise stops at 250); 500..<1500 was evicted.
        XCTAssertEqual(snapshot.gaps.first, 250..<1500)
        XCTAssertTrue(snapshot.isFullyAccounted)
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
    }

    func testFinishIsIdempotentAndCloseRejectsFurtherAudio() async throws {
        let probe = Probe()
        let session = try makeSession([ProbeEngine(id: "primary", probe: probe)])
        await session.start()
        try await feed(session, to: 3000)
        async let first = session.finish()
        async let second = session.finish()
        let (a, b) = await (first, second)
        XCTAssertEqual(a, b)
        let third = await session.finish()
        XCTAssertEqual(a, third)
        let finishCalls = await probe.finishCalls
        XCTAssertEqual(finishCalls, 1, "the engine is finished once, however often finish() is called")
        do {
            try await session.ingest(AudioChunk(start: 3000, frameCount: 10))
            XCTFail("ingest after finish must throw")
        } catch {
            XCTAssertEqual(error as? SpeechFailoverError, .sessionClosed)
        }
    }

    func testFinishWithoutStartDeclaresEverythingLost() async throws {
        let session = try makeSession([engine("primary")])
        try await feed(session, to: 2000)
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.state, .failed(.notStarted))
        XCTAssertEqual(snapshot.gaps, [0..<2000])
        XCTAssertTrue(snapshot.isFullyAccounted)
    }

    func testRejectsDuplicateEngineIDsAndInvalidPolicy() {
        XCTAssertThrowsError(try makeSession([engine("a"), engine("a")])) {
            XCTAssertEqual($0 as? SpeechFailoverError, .duplicateEngineID("a"))
        }
        let cases: [(FailoverPolicy, String)] = [
            (FailoverPolicy(maxFailovers: -1), "maxFailovers must be >= 0"),
            (FailoverPolicy(failuresPerEngine: 0), "failuresPerEngine must be >= 1"),
            (FailoverPolicy(callTimeout: .zero), "callTimeout must be > 0 and at most one day"),
            (FailoverPolicy(callTimeout: .seconds(86_401)), "callTimeout must be > 0 and at most one day"),
            (FailoverPolicy(startTimeout: .zero), "startTimeout must be > 0 and at most one day"),
            (FailoverPolicy(startTimeout: .seconds(Int64.max)), "startTimeout must be > 0 and at most one day"),
            (FailoverPolicy(replayBufferFrames: 0), "replayBufferFrames must be > 0"),
            (FailoverPolicy(replayPrerollFrames: -1), "replayPrerollFrames must be >= 0"),
            (FailoverPolicy(seamToleranceFrames: -1), "seamToleranceFrames must be >= 0"),
        ]
        for (policy, message) in cases {
            XCTAssertThrowsError(try makeSession([engine("a")], policy: policy)) {
                XCTAssertEqual($0 as? SpeechFailoverError, .invalidConfiguration(message))
            }
        }
    }

    /// `finish()` arrives while the first engine is still starting. It must wait for the start, so
    /// the engine cannot write into a transcript that was already settled.
    func testFinishDuringStartWaitsForTheEngineInsteadOfSettlingEarly() async throws {
        let gate = Gate()
        let session = try makeSession([ProbeEngine(id: "primary", probe: Probe(), startGate: gate)])
        try await feed(session, to: 3000)
        let starter = Task { await session.start() }
        try await waitUntil { await gate.isWaiting }
        let finisher = Task { await session.finish() }
        try await waitUntil { await session.isClosed } // finish() has started and is waiting on start
        await gate.open()
        await starter.value
        let final = await finisher.value
        let after = await session.snapshot
        XCTAssertEqual(final.state, .finished("primary"))
        XCTAssertEqual(final.finalized.map(\.text), ["the", "replay"])
        XCTAssertEqual(final, after, "nothing may change after finish() returned")
    }

    func testEngineThatHangsWhileStartingTimesOutAndIsReplaced() async throws {
        let signal = Signal()
        let session = try makeSession(
            [ProbeEngine(id: "primary", probe: Probe(), hang: .start, signal: signal), engine("fallback")],
            sleep: { _ in try await signal.wait() })
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        guard expectCount(snapshot.failovers, 1) else { return }
        XCTAssertEqual(snapshot.failovers[0].cause.call, .start)
        XCTAssertTrue(snapshot.failovers[0].cause.timedOut)
    }

    func testEngineThatHangsWhileFinishingTimesOutAndTheReplacementFinishes() async throws {
        let signal = Signal()
        let probe = Probe()
        let session = try makeSession(
            [ProbeEngine(id: "primary", probe: probe, hang: .finish, signal: signal), engine("fallback")],
            sleep: { _ in try await signal.wait() })
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertEqual(snapshot.state, .finished("fallback"))
        guard expectCount(snapshot.failovers, 1) else { return }
        XCTAssertEqual(snapshot.failovers[0].cause.call, .finish)
        XCTAssertTrue(snapshot.failovers[0].cause.timedOut)
        try await waitUntil { await probe.cancelCalls == 1 } // the abandoned stream is told to release its model
    }

    func testCancelDeclaresTheRestLostCancelsTheStreamAndClosesTheSession() async throws {
        let probe = Probe()
        let session = try makeSession([ProbeEngine(id: "primary", probe: probe)])
        await session.start()
        try await feed(session, to: 6000)
        let snapshot = await session.cancel()
        XCTAssertEqual(snapshot.state, .failed(.cancelled))
        XCTAssertTrue(snapshot.isFinished)
        XCTAssertEqual(snapshot.watermark, 6000)
        XCTAssertEqual(snapshot.gaps.last?.upperBound, 6000)
        XCTAssertEqual(snapshot.finalized.map(\.text), ["the", "replay", "buffer"], "only what was finalized before the cancel")
        try await waitUntil { await probe.cancelCalls == 1 }
        do {
            try await session.ingest(AudioChunk(start: 6000, frameCount: 10))
            XCTFail("ingest after cancel must throw")
        } catch {
            XCTAssertEqual(error as? SpeechFailoverError, .sessionClosed)
        }
        let again = await session.finish()
        XCTAssertEqual(again, snapshot)
    }

    /// The engine hangs and the timer never fires; `cancel()` must still return, and the hung
    /// call's eventual failure must not start a replacement engine.
    func testCancelInterruptsAHungCallAndDoesNotFailOver() async throws {
        let signal = Signal()
        let session = try makeSession([HangingEngine(id: "primary", hangAfter: 3000, signal: signal), engine("fallback")])
        await session.start()
        let producer = Task { try await feed(session, to: 6000) }
        try await waitUntil { await signal.isSet }
        let snapshot = await session.cancel()
        do {
            try await producer.value // its next chunk hits the closed session
            XCTFail("the producer's next ingest must throw")
        } catch {
            XCTAssertEqual(error as? SpeechFailoverError, .sessionClosed)
        }
        XCTAssertEqual(snapshot.state, .failed(.cancelled))
        XCTAssertEqual(snapshot.failovers, [])
        let later = await session.snapshot
        XCTAssertEqual(later, snapshot)
    }

    func testStateShowsSwitchingWhileTheReplacementStarts() async throws {
        let gate = Gate()
        let session = try makeSession([
            engine("primary", faults: [.throwsOnFeed(atFrame: 3000)]),
            ProbeEngine(id: "fallback", probe: Probe(), startGate: gate),
        ])
        await session.start()
        let producer = Task { try await feed(session, to: sentenceEnd) }
        try await waitUntil { await gate.isWaiting }
        let during = await session.snapshot
        XCTAssertEqual(during.state, .switching(from: "primary"))
        XCTAssertEqual(during.volatile, [], "the failed engine's hypothesis is gone")
        await gate.open()
        try await producer.value
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.state, .finished("fallback"))
    }

    /// Audio ingested before `start()` that the buffer could not hold was never heard by any
    /// engine: it is declared lost and counted as an overrun.
    func testAudioEvictedBeforeStartIsDeclaredLostAndCountedAsOverrun() async throws {
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 1000, replayPrerollFrames: 0)
        let session = try makeSession([engine("primary")], policy: policy)
        try await feed(session, to: 3000)
        await session.start()
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.overruns, 1)
        XCTAssertEqual(snapshot.gaps.first, 0..<2000)
        XCTAssertEqual(snapshot.failovers, [])
    }

    /// Real engines disagree on word boundaries. Here the fallback places every word 20 frames
    /// earlier than the primary, so the first word it finalizes ("keeps") starts just behind the
    /// primary's last promise (in the silence after "buffer"). It must be kept, not dropped.
    func testReplacementStartingAWordBehindTheWatermarkInSilenceKeepsIt() async throws {
        let shifted = script(sentence).map { RecognizedWord(range: ($0.range.lowerBound - 20)..<($0.range.upperBound - 20), text: $0.text) }
        let session = try makeSession([
            engine("primary", lag: 500, faults: [.throwsOnFeed(atFrame: 6000)]),
            engine("fallback", words: shifted),
        ])
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertEqual(snapshot.acceptedAcrossSeam, 1)
        XCTAssertEqual(snapshot.gaps, [])
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
    }

    /// The fallback starts "keeps" 50 frames inside "buffer" (overlap within the tolerance): a
    /// new word, kept with its start clamped to the end of "buffer".
    func testReplacementOverlappingTheLastWordWithinToleranceKeepsTheWordClamped() async throws {
        var early = script(sentence)
        early[3] = RecognizedWord(range: 4200..<5750, text: "keeps")
        // A 1000-frame pre-roll makes the fallback re-hear from 3500, so it hears that early start.
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 100_000, replayPrerollFrames: 1000)
        let session = try makeSession([
            engine("primary", lag: 500, faults: [.throwsOnFeed(atFrame: 6000)]),
            engine("fallback", words: early),
        ], policy: policy)
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertEqual(snapshot.finalized.first { $0.text == "keeps" }?.range, 4250..<5750)
        XCTAssertEqual(snapshot.acceptedAcrossSeam, 1)
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
    }

    /// The primary hangs inside a call that ignores cancellation (a stuck native runtime). The
    /// deadline must still move the session on; the stuck call is abandoned.
    func testEngineThatIgnoresCancellationIsAbandonedAtTheDeadline() async throws {
        let gate = Gate()
        let signal = Signal()
        let session = try makeSession(
            [LateAnswerEngine(id: "stuck", gate: gate, signal: signal), engine("fallback")],
            sleep: { _ in try await signal.wait() })
        await session.start()
        try await feed(session, to: 6000) // the stuck call is abandoned; the fallback takes over
        let beforeLateAnswer = await session.snapshot
        XCTAssertEqual(beforeLateAnswer.state, .running("fallback"))
        // Let the abandoned call answer while the session is still live and the fallback still
        // being fed: the answer (a word over 0..<500) must not reach the ledger.
        await gate.open()
        try await waitUntil { await gate.hasReturned }
        try await Task.sleep(for: .milliseconds(50))
        let afterLateAnswer = await session.snapshot
        XCTAssertEqual(afterLateAnswer, beforeLateAnswer, "the late answer changed nothing, not even a counter")
        try await feed(session, from: 6000, to: sentenceEnd)
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.state, .finished("fallback"))
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
        XCTAssertEqual(snapshot.failovers.first?.cause.timedOut, true)
    }

    /// The fallback hears "buffer keeps" as one word. It overlaps "buffer", already transcribed,
    /// far beyond the tolerance: dropped, and the audio it covers past the watermark is declared
    /// lost, so "keeps" is visibly missing rather than silently.
    func testReplacementThatMergesAcrossTheSeamDeclaresTheMergedTailLost() async throws {
        var merged = script(sentence)
        merged.replaceSubrange(2...3, with: [RecognizedWord(range: 3250..<5750, text: "buffer keeps")])
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 100_000, replayPrerollFrames: 2000)
        let session = try makeSession([
            engine("primary", lag: 500, faults: [.throwsOnFeed(atFrame: 6000)]),
            engine("fallback", words: merged),
        ], policy: policy)
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.droppedStraddling, 1)
        XCTAssertEqual(snapshot.gaps, [4750..<5750])
        XCTAssertEqual(snapshot.finalized.map(\.text).filter { $0 == "buffer" }.count, 1)
        XCTAssertFalse(snapshot.finalized.contains { $0.text.contains("keeps") })
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
    }

    func testStartUsesStartTimeoutAndFeedAndFinishUseCallTimeout() async throws {
        let recorder = DeadlineRecorder()
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(61), startTimeout: .seconds(97), replayBufferFrames: 100_000, replayPrerollFrames: 0)
        let session = try makeSession([engine("primary")], policy: policy, sleep: { duration in
            await recorder.record(duration)
            try await Task.sleep(for: .seconds(3_600))
        })
        _ = try await run(session)
        let requested = await recorder.requested
        guard requested.count > 2 else { return XCTFail("expected a start, feeds and a finish, got \(requested)") }
        XCTAssertEqual(requested.first, .seconds(97), "makeStream")
        XCTAssertEqual(Set(requested.dropFirst()), [.seconds(61)], "feed and finish")
    }

    /// The engine ignores cancellation and answers after the session was cancelled. The answer
    /// must be discarded: the transcript was already settled.
    func testCancelReturnsWithoutWaitingForAStuckCallAndItsLateAnswerIsDiscarded() async throws {
        let gate = Gate()
        let session = try makeSession([LateAnswerEngine(gate: gate)])
        await session.start()
        let producer = Task { try await session.ingest(AudioChunk(start: 0, frameCount: 500)) }
        try await waitUntil { await gate.isWaiting }
        let snapshot = await session.cancel() // returns although the engine call is still stuck
        await gate.open()
        try await producer.value
        try await Task.sleep(for: .milliseconds(50)) // give the late answer every chance to land
        let later = await session.snapshot
        XCTAssertEqual(snapshot.state, .failed(.cancelled))
        XCTAssertEqual(snapshot.finalized, [])
        XCTAssertEqual(snapshot.gaps, [0..<500])
        XCTAssertEqual(later, snapshot)
    }

    /// Conditions are read at every routing decision: the heavy engine is skipped while the phone
    /// is hot, then chosen at the failover after it cooled down.
    func testRouterRereadsDeviceConditionsAtFailover() async throws {
        let hot = DeviceConditions(availableMemoryMB: 4096, thermal: .serious, installedAssets: [])
        let box = ConditionsBox(hot)
        let session = try TranscriptionSession(
            engines: [
                engine("heavy", caps: capabilities(heavy: true)),
                engine("light", faults: [.throwsOnFeed(atFrame: 3000)]),
            ],
            locale: "en-US",
            policy: FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 100_000, replayPrerollFrames: 0),
            conditions: { box.current },
            sleep: neverTimesOut)
        await session.start()
        let first = await session.snapshot
        XCTAssertEqual(first.state, .running("light"))
        box.set(roomyDevice)
        let snapshot = try await { try await feed(session, to: sentenceEnd); return await session.finish() }()
        XCTAssertEqual(snapshot.state, .finished("heavy"))
        XCTAssertEqual(snapshot.finalized.map(\.text), sentence)
    }

    /// finish() is waiting on an engine whose finish hangs and whose timer never fires; cancel()
    /// must interrupt it rather than wait forever.
    func testCancelInterruptsAFinishThatIsWaitingOnTheEngine() async throws {
        let signal = Signal()
        let session = try makeSession([ProbeEngine(id: "primary", probe: Probe(), hang: .finish, signal: signal)])
        await session.start()
        try await feed(session, to: 3000)
        let finisher = Task { await session.finish() }
        try await waitUntil { await signal.isSet }
        let cancelled = await session.cancel()
        let finished = await finisher.value
        XCTAssertEqual(cancelled.state, .failed(.cancelled))
        XCTAssertEqual(finished, cancelled)
        XCTAssertEqual(cancelled.gaps.last?.upperBound, 3000)
    }

    /// makeStream misses startTimeout but the engine (ignoring cancellation) still hands back a
    /// stream later. Nobody uses it, so it must be told to cancel and release its model.
    func testStreamThatFinishesStartingAfterItsDeadlineIsCancelled() async throws {
        let gate = Gate()
        let signal = Signal()
        let probe = Probe()
        let session = try makeSession(
            [ProbeEngine(id: "slow", probe: probe, startGate: gate, signal: signal, startIgnoresCancellation: true), engine("fallback")],
            sleep: { _ in try await signal.wait() })
        let snapshot = try await run(session)
        XCTAssertEqual(snapshot.state, .finished("fallback"))
        XCTAssertEqual(snapshot.failovers.first?.cause.call, .start)
        await gate.open()
        try await waitUntil { await probe.cancelCalls == 1 }
    }

    /// Cancelled while the first engine is still starting (and ignoring cancellation): no
    /// replacement is started, no failure is recorded, and the stream it hands back late is
    /// cancelled.
    func testCancelWhileTheFirstEngineIsStartingStartsNothingElse() async throws {
        let gate = Gate()
        let probe = Probe()
        let fallbackProbe = Probe()
        let session = try makeSession([
            ProbeEngine(id: "primary", probe: probe, startGate: gate, startIgnoresCancellation: true),
            ProbeEngine(id: "fallback", probe: fallbackProbe),
        ])
        let starter = Task { await session.start() }
        try await waitUntil { await gate.isWaiting }
        let snapshot = await session.cancel()
        await starter.value
        await gate.open()
        try await waitUntil { await probe.cancelCalls == 1 }
        XCTAssertEqual(snapshot.state, .failed(.cancelled))
        XCTAssertEqual(snapshot.failovers, [])
        let fallbackStarts = await fallbackProbe.makeCalls
        XCTAssertEqual(fallbackStarts, 0)
    }

    /// Cancelled while a replacement is starting: the replacement's start is abandoned and no
    /// further engine is tried.
    func testCancelWhileAReplacementIsStartingTriesNoFurtherEngine() async throws {
        let gate = Gate()
        let thirdProbe = Probe()
        let session = try makeSession([
            engine("primary", faults: [.throwsOnFeed(atFrame: 3000)]),
            ProbeEngine(id: "fallback", probe: Probe(), startGate: gate),
            ProbeEngine(id: "third", probe: thirdProbe),
        ])
        await session.start()
        let producer = Task { try await feed(session, to: 6000) }
        try await waitUntil { await gate.isWaiting }
        let snapshot = await session.cancel()
        _ = try? await producer.value
        XCTAssertEqual(snapshot.state, .failed(.cancelled))
        let thirdStarts = await thirdProbe.makeCalls
        XCTAssertEqual(thirdStarts, 0, "no engine is tried after cancel")
        XCTAssertEqual(snapshot.failovers.count, 1, "the primary's failure still gets its one record")
        XCTAssertEqual(snapshot.failovers.first?.failed, "primary")
        XCTAssertEqual(snapshot.failovers.first?.cause.call, .feed)
        XCTAssertEqual(snapshot.failovers.first?.outcome, .recognitionStopped(.cancelled))
    }

    /// The first engine fails to start, and while the second is starting a producer that does not
    /// await `ingest` overflows the buffer. No engine ever heard the evicted audio, so it is an
    /// overrun as well as a declared loss.
    func testAudioEvictedWhileNoEngineHasHeardItIsAnOverrun() async throws {
        let gate = Gate()
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 1000, replayPrerollFrames: 0)
        let session = try makeSession([
            engine("primary", faults: [.failsToStart]),
            ProbeEngine(id: "fallback", probe: Probe(), startGate: gate),
        ], policy: policy)
        let starter = Task { await session.start() }
        try await waitUntil { await gate.isWaiting }
        var producers: [Task<Void, any Error>] = []
        for index in Int64(0)..<4 {
            producers.append(Task { try await session.ingest(AudioChunk(start: index * 500, frameCount: 500)) })
            try await waitUntil { await session.snapshot.audioEnd == (index + 1) * 500 }
        }
        await gate.open()
        await starter.value
        for producer in producers { try await producer.value }
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.overruns, 1)
        XCTAssertEqual(snapshot.gaps.first, 0..<1000)
        XCTAssertEqual(snapshot.failovers.first?.outcome, .replacedBy("fallback", replayFrom: 1000, lostToEviction: 0..<1000))
        XCTAssertTrue(snapshot.isFullyAccounted)
    }

    /// Replay audio the failed engine had heard, evicted by a producer that does not await before
    /// the replacement re-heard it, is declared lost but is not an overrun: an engine heard it.
    func testReplayAudioEvictedBeforeTheReplacementReheardItIsNotAnOverrun() async throws {
        let gate = Gate()
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 2000, replayPrerollFrames: 0)
        let session = try makeSession([
            engine("primary", faults: [.throwsOnFeed(atFrame: 3000)]),
            GatedEngine(gate: gate),
        ], policy: policy)
        await session.start()
        try await feed(session, to: 3000)
        var producers: [Task<Void, any Error>] = []
        producers.append(Task { try await session.ingest(AudioChunk(start: 3000, frameCount: 500)) })
        try await waitUntil { await gate.isWaiting } // the replacement's first replay feed is held
        let replayFrom = await session.snapshot.failovers.first.flatMap { record -> FramePosition? in
            if case .replacedBy(_, let from, _) = record.outcome { return from }
            return nil
        }
        XCTAssertNotNil(replayFrom)
        for index in Int64(7)..<10 {
            producers.append(Task { try await session.ingest(AudioChunk(start: index * 500, frameCount: 500)) })
            try await waitUntil { await session.snapshot.audioEnd == (index + 1) * 500 }
        }
        await gate.open()
        for producer in producers { try await producer.value }
        let snapshot = await session.finish()
        XCTAssertGreaterThan(snapshot.lostFrames, 0, "evicted replay audio is declared lost")
        XCTAssertEqual(snapshot.overruns, 0, "the primary had heard everything that was evicted")
        XCTAssertTrue(snapshot.isFullyAccounted)
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
    }

    /// The same, with the source skipping audio just before the crash: the stretch it skipped was
    /// never in the buffer, so it cannot make heard replay audio count as an overrun.
    func testDiscontinuityNextToEvictedReplayAudioIsNotAnOverrun() async throws {
        let gate = Gate()
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 2000, replayPrerollFrames: 0)
        let session = try makeSession([
            engine("primary", faults: [.throwsOnFeed(atFrame: 3500)]),
            GatedEngine(gate: gate),
        ], policy: policy)
        await session.start()
        try await feed(session, to: 3000)
        var producers: [Task<Void, any Error>] = []
        producers.append(Task { try await session.ingest(AudioChunk(start: 3500, frameCount: 500)) }) // skips 3000..<3500
        try await waitUntil { await gate.isWaiting }
        for index in Int64(8)..<11 {
            producers.append(Task { try await session.ingest(AudioChunk(start: index * 500, frameCount: 500)) })
            try await waitUntil { await session.snapshot.audioEnd == (index + 1) * 500 }
        }
        await gate.open()
        for producer in producers { try await producer.value }
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.sourceDiscontinuities, 1)
        XCTAssertGreaterThan(snapshot.lostFrames, 0, "evicted replay audio is declared lost")
        XCTAssertEqual(snapshot.overruns, 0, "everything evicted had been heard by the primary")
        XCTAssertTrue(snapshot.isFullyAccounted)
    }

    /// At failover the oldest buffered frame lies past a stretch the source skipped; everything
    /// evicted had been heard, so the loss is declared but is not an overrun.
    func testLossAtFailoverAfterADiscontinuityIsNotAnOverrun() async throws {
        let policy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 500, replayPrerollFrames: 0)
        let session = try makeSession([
            engine("primary", faults: [.throwsOnFeed(atFrame: 3500)]),
            engine("fallback"),
        ], policy: policy)
        await session.start()
        try await feed(session, to: 3000)
        try await feed(session, from: 3500, to: sentenceEnd)
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.sourceDiscontinuities, 1)
        guard expectCount(snapshot.failovers, 1) else { return }
        guard case .replacedBy(_, _, let lost?) = snapshot.failovers[0].outcome else {
            return XCTFail("expected a replacement with audio lost to eviction")
        }
        XCTAssertEqual(lost.upperBound, 3500, "the gap runs to the oldest buffered frame, past the skipped stretch")
        XCTAssertEqual(snapshot.overruns, 0, "everything evicted (through 3000) had been heard")
        XCTAssertTrue(snapshot.isFullyAccounted)
    }

    /// A source that skips audio is not an overrun: nothing was evicted unheard.
    func testSourceDiscontinuityIsNotAnOverrun() async throws {
        let session = try makeSession([engine("primary")])
        await session.start()
        try await feed(session, to: 3000)
        try await feed(session, from: 4000, to: sentenceEnd)
        let snapshot = await session.finish()
        XCTAssertEqual(snapshot.sourceDiscontinuities, 1)
        XCTAssertEqual(snapshot.overruns, 0)
        XCTAssertEqual(snapshot.gaps, [])
    }
}
