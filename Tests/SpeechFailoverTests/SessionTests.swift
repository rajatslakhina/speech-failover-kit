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
        XCTAssertGreaterThan(snapshot.droppedBehindWatermark, 0, "the replay must actually have re-recognised a finalized word")
        XCTAssertEqual(snapshot.gaps, [])
        XCTAssertTrue(snapshot.isFullyAccounted)
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
        guard expectCount(snapshot.failovers, 1) else { return }
        // Primary heard 6000 frames with lag 500, so "keeps" (4750..<5750) was in progress at 5500:
        // its promise stopped at 4750. Replay is whole chunks: the fallback re-hears 3000..<6000.
        XCTAssertEqual(snapshot.failovers[0].outcome, .replacedBy("fallback", replayFrom: 3000, lostToEviction: nil))
        XCTAssertEqual(snapshot.failovers[0].cause.call, .feed)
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
        XCTAssertEqual(snapshot.droppedBehindWatermark, 1, "\"buffer\" (3250..<4250) is heard again in the pre-roll")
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
        XCTAssertTrue(snapshot.isFullyAccounted)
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
        XCTAssertTrue(snapshot.isFullyAccounted)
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
        // The engine heard 0..<500 ("the" in progress: promise stops at 250); 500..<1500 was evicted.
        XCTAssertEqual(snapshot.gaps.first, 250..<1500)
        XCTAssertTrue(snapshot.isFullyAccounted)
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [])
    }

    func testFinishIsIdempotentAndCloseRejectsFurtherAudio() async throws {
        let session = try makeSession([engine("primary")])
        await session.start()
        try await feed(session, to: 3000)
        async let first = session.finish()
        async let second = session.finish()
        let (a, b) = await (first, second)
        XCTAssertEqual(a, b)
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
        for policy in [
            FailoverPolicy(maxFailovers: -1),
            FailoverPolicy(failuresPerEngine: 0),
            FailoverPolicy(callTimeout: .zero),
            FailoverPolicy(replayBufferFrames: 0),
            FailoverPolicy(replayPrerollFrames: -1),
        ] {
            XCTAssertThrowsError(try makeSession([engine("a")], policy: policy))
        }
    }
}
