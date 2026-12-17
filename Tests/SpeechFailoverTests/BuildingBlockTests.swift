import XCTest
@testable import SpeechFailover

final class AudioChunkTests: XCTestCase {
    func testRejectsNegativeStartEmptyChunkAndEndOverflow() {
        XCTAssertThrowsError(try AudioChunk(start: -1, frameCount: 10)) {
            XCTAssertEqual($0 as? SpeechFailoverError, .invalidChunk(start: -1, frameCount: 10))
        }
        XCTAssertThrowsError(try AudioChunk(start: 0, frameCount: 0))
        XCTAssertThrowsError(try AudioChunk(start: 0, samples: []))
        XCTAssertThrowsError(try AudioChunk(start: .max - 1, frameCount: 2)) {
            XCTAssertEqual($0 as? SpeechFailoverError, .chunkOverflow(start: .max - 1, frameCount: 2))
        }
        XCTAssertEqual(try AudioChunk(start: .max - 2, frameCount: 2).end, .max)
    }

    func testSampleInitializerDerivesFrameCount() throws {
        let chunk = try AudioChunk(start: 10, samples: [0.1, 0.2, 0.3])
        XCTAssertEqual(chunk.frameCount, 3)
        XCTAssertEqual(chunk.end, 13)
    }
}

final class AudioRingBufferTests: XCTestCase {
    func testEvictsOldestWholeChunksToStayWithinCapacity() throws {
        var buffer = try AudioRingBuffer(capacityFrames: 1000)
        for start in stride(from: Int64(0), to: 2000, by: 400) {
            try buffer.append(AudioChunk(start: start, frameCount: 400))
            XCTAssertLessThanOrEqual(buffer.retainedFrames, 1000)
        }
        // Chunks 0..<400 ... 1600..<2000; capacity 1000 keeps the last two (800 frames).
        XCTAssertEqual(buffer.retainedFrames, 800)
        XCTAssertEqual(buffer.oldestRetained, 1200)
        XCTAssertEqual(buffer.evictedThrough, 1200)
        XCTAssertEqual(buffer.end, 2000)
    }

    func testRejectsOverlappingAndOversizedChunksAndCountsDiscontinuities() throws {
        var buffer = try AudioRingBuffer(capacityFrames: 1000)
        try buffer.append(AudioChunk(start: 0, frameCount: 500))
        XCTAssertThrowsError(try buffer.append(AudioChunk(start: 499, frameCount: 10))) {
            XCTAssertEqual($0 as? SpeechFailoverError, .overlappingAudio(expectedAtLeast: 500, got: 499))
        }
        XCTAssertThrowsError(try buffer.append(AudioChunk(start: 500, frameCount: 1001))) {
            XCTAssertEqual($0 as? SpeechFailoverError, .chunkLargerThanBuffer(frameCount: 1001, capacity: 1000))
        }
        XCTAssertEqual(buffer.discontinuities, 0)
        try buffer.append(AudioChunk(start: 700, frameCount: 100))
        XCTAssertEqual(buffer.discontinuities, 1)
        XCTAssertThrowsError(try AudioRingBuffer(capacityFrames: 0))
    }

    func testFirstChunkEndingAfterFindsBoundariesExactly() throws {
        var buffer = try AudioRingBuffer(capacityFrames: 10_000)
        XCTAssertNil(buffer.firstChunk(endingAfter: 0), "empty buffer")
        for start in stride(from: Int64(0), to: 1000, by: 100) {
            try buffer.append(AudioChunk(start: start, frameCount: 100))
        }
        XCTAssertEqual(buffer.firstChunk(endingAfter: 0)?.start, 0)
        XCTAssertEqual(buffer.firstChunk(endingAfter: 99)?.start, 0)
        XCTAssertEqual(buffer.firstChunk(endingAfter: 100)?.start, 100, "a chunk ending exactly at the position is already heard")
        XCTAssertEqual(buffer.firstChunk(endingAfter: 950)?.start, 900)
        XCTAssertNil(buffer.firstChunk(endingAfter: 1000))
        XCTAssertEqual(buffer.firstChunk(endingAfter: -5)?.start, 0)
    }

    func testManyEvictionsKeepExactlyTheNewestChunks() throws {
        var buffer = try AudioRingBuffer(capacityFrames: 1000)
        for index in 0..<5000 {
            try buffer.append(AudioChunk(start: Int64(index) * 100, frameCount: 100))
        }
        XCTAssertEqual(buffer.retainedChunkCount, 10)
        XCTAssertEqual(buffer.oldestRetained, 499_000)
        XCTAssertEqual(buffer.firstChunk(endingAfter: 0)?.start, 499_000)
    }
}

final class TranscriptLedgerTests: XCTestCase {
    private func word(_ range: Range<Int64>, _ text: String = "w") -> RecognizedWord {
        RecognizedWord(range: range, text: text)
    }

    func testFinalizedWordBehindWatermarkIsDroppedAndCounted() {
        var ledger = TranscriptLedger()
        ledger.apply(.finalized([word(0..<100, "a"), word(100..<200, "b")], through: 200), from: "x", heardThrough: 300)
        // A replacement engine re-recognises "b" and then says "c".
        ledger.apply(.finalized([word(100..<200, "b"), word(200..<250, "c")], through: 250), from: "y", heardThrough: 300)
        XCTAssertEqual(ledger.finalized.map(\.text), ["a", "b", "c"])
        XCTAssertEqual(ledger.finalized.map(\.engine), ["x", "x", "y"])
        XCTAssertEqual(ledger.droppedDuplicates, 1)
        XCTAssertEqual(ledger.droppedStraddling, 0)
        XCTAssertEqual(ledger.watermark, 250)
    }

    func testWordsBehindTheWatermarkAreDroppedAsDuplicatesOrInsideGaps() {
        var ledger = TranscriptLedger()
        ledger.declareGap(upTo: 100)
        ledger.apply(.finalized([word(100..<200, "a")], through: 250), from: "x", heardThrough: 400)
        ledger.apply(.finalized([word(50..<150, "in-gap"), word(150..<200, "dup")], through: 250), from: "y", heardThrough: 400)
        XCTAssertEqual(ledger.finalized.map(\.text), ["a"])
        XCTAssertEqual(ledger.droppedInsideGaps, 1)
        XCTAssertEqual(ledger.droppedDuplicates, 1)
        XCTAssertEqual(ledger.watermark, 250)
        XCTAssertEqual(ledger.gaps, [0..<100])
    }

    /// The old engine promised through 150 (after "a"); the replacement places the next word's
    /// start at 120. It overlaps no transcribed word, so it is a new word, kept with its start.
    func testWordCrossingTheWatermarkWithoutOverlapIsAcceptedAcrossTheSeam() {
        var ledger = TranscriptLedger(seamToleranceFrames: 20)
        ledger.apply(.finalized([word(0..<100, "a")], through: 150), from: "x", heardThrough: 400)
        ledger.apply(.finalized([word(120..<250, "b")], through: 250), from: "y", heardThrough: 400)
        XCTAssertEqual(ledger.finalized.map(\.text), ["a", "b"])
        XCTAssertEqual(ledger.finalized.last?.range, 120..<250)
        XCTAssertEqual(ledger.acceptedAcrossSeam, 1)
        XCTAssertEqual(ledger.gaps, [])
    }

    func testCrossingWordOverlappingThePreviousWordWithinToleranceIsClampedToIt() {
        var ledger = TranscriptLedger(seamToleranceFrames: 20)
        ledger.apply(.finalized([word(0..<100, "a")], through: 100), from: "x", heardThrough: 400)
        ledger.apply(.finalized([word(90..<200, "b")], through: 200), from: "y", heardThrough: 400)
        XCTAssertEqual(ledger.finalized.map(\.range), [0..<100, 100..<200], "no audio covered twice")
        XCTAssertEqual(TranscriptAuditor.audit(tokens: ledger.finalized, gaps: ledger.gaps), [])
    }

    /// The replacement hears "a" again with a later end (or as one word with what follows). It
    /// overlaps "a" by more than the tolerance, so it is dropped, and the audio from the
    /// watermark to its end is declared lost rather than silently settled.
    func testCrossingWordOverlappingThePreviousWordBeyondToleranceIsDroppedAndItsTailDeclaredLost() {
        var ledger = TranscriptLedger(seamToleranceFrames: 20)
        ledger.apply(.finalized([word(0..<100, "a")], through: 100), from: "x", heardThrough: 400)
        ledger.apply(.finalized([word(5..<130, "a-and-more")], through: 130), from: "y", heardThrough: 400)
        XCTAssertEqual(ledger.finalized.map(\.text), ["a"])
        XCTAssertEqual(ledger.droppedStraddling, 1)
        XCTAssertEqual(ledger.gaps, [100..<130])
        XCTAssertEqual(ledger.watermark, 130)
    }

    /// Overlap exactly at the allowance is a new word; one frame more is a repeat.
    func testSeamToleranceBoundary() {
        var accepted = TranscriptLedger(seamToleranceFrames: 20)
        accepted.apply(.finalized([word(0..<100, "a")], through: 100), from: "x", heardThrough: 400)
        accepted.apply(.finalized([word(80..<200, "b")], through: 200), from: "y", heardThrough: 400)
        XCTAssertEqual(accepted.finalized.map(\.text), ["a", "b"])
        XCTAssertEqual(accepted.acceptedAcrossSeam, 1)

        var dropped = TranscriptLedger(seamToleranceFrames: 20)
        dropped.apply(.finalized([word(0..<100, "a")], through: 100), from: "x", heardThrough: 400)
        dropped.apply(.finalized([word(79..<200, "b")], through: 200), from: "y", heardThrough: 400)
        XCTAssertEqual(dropped.finalized.map(\.text), ["a"])
        XCTAssertEqual(dropped.droppedStraddling, 1)
        XCTAssertEqual(dropped.gaps, [100..<200])
    }

    /// With a generous tolerance, a short word heard again a little later must still not pass as a
    /// new word: the allowance is capped at half the transcribed word's length.
    func testShortReheardWordCrossingTheWatermarkIsNotWrittenTwice() {
        var ledger = TranscriptLedger(seamToleranceFrames: 800)
        ledger.apply(.finalized([word(1000..<1800, "a")], through: 1800), from: "x", heardThrough: 4000)
        ledger.apply(.finalized([word(1050..<1850, "a")], through: 1850), from: "y", heardThrough: 4000)
        XCTAssertEqual(ledger.finalized.map(\.text), ["a"])
        XCTAssertEqual(ledger.droppedDuplicates, 1, "a 50-frame tail cannot hold a word: a plain repeat")
        XCTAssertEqual(ledger.gaps, [])
    }

    /// The allowance is exactly half the previous word when that is below the tolerance.
    func testSeamAllowanceIsCappedAtExactlyHalfThePreviousWord() {
        var kept = TranscriptLedger(seamToleranceFrames: 800)
        kept.apply(.finalized([word(0..<800, "a")], through: 800), from: "x", heardThrough: 4000)
        kept.apply(.finalized([word(400..<2000, "b")], through: 2000), from: "y", heardThrough: 4000)
        XCTAssertEqual(kept.finalized.map(\.text), ["a", "b"])

        var dropped = TranscriptLedger(seamToleranceFrames: 800)
        dropped.apply(.finalized([word(0..<800, "a")], through: 800), from: "x", heardThrough: 4000)
        dropped.apply(.finalized([word(399..<2000, "b")], through: 2000), from: "y", heardThrough: 4000)
        XCTAssertEqual(dropped.finalized.map(\.text), ["a"])
        XCTAssertEqual(dropped.droppedStraddling, 1)
    }

    /// A repeat whose tail past the watermark is exactly the tolerance is a plain repeat; one frame
    /// more and that tail is declared lost.
    func testRepeatTailBoundary() {
        var repeatOnly = TranscriptLedger(seamToleranceFrames: 20)
        repeatOnly.apply(.finalized([word(0..<100, "a")], through: 100), from: "x", heardThrough: 400)
        repeatOnly.apply(.finalized([word(10..<120, "a")], through: 120), from: "y", heardThrough: 400)
        XCTAssertEqual(repeatOnly.droppedDuplicates, 1)
        XCTAssertEqual(repeatOnly.gaps, [])

        var lostTail = TranscriptLedger(seamToleranceFrames: 20)
        lostTail.apply(.finalized([word(0..<100, "a")], through: 100), from: "x", heardThrough: 400)
        lostTail.apply(.finalized([word(10..<121, "a")], through: 121), from: "y", heardThrough: 400)
        XCTAssertEqual(lostTail.droppedStraddling, 1)
        XCTAssertEqual(lostTail.gaps, [100..<121])
    }

    func testVolatileWordReachingPastTheWatermarkIsKeptClampedToIt() {
        var ledger = TranscriptLedger()
        ledger.apply(.finalized([word(0..<100, "a")], through: 150), from: "x", heardThrough: 400)
        ledger.apply(.volatile([word(120..<250, "b")]), from: "y", heardThrough: 400)
        XCTAssertEqual(ledger.volatile.map(\.range), [150..<250])
    }

    func testCrossingWordTouchingAGapExtendsTheGap() {
        var ledger = TranscriptLedger(seamToleranceFrames: 20)
        ledger.declareGap(upTo: 100)
        ledger.apply(.finalized([word(50..<150, "x")], through: 150), from: "y", heardThrough: 400)
        XCTAssertEqual(ledger.finalized, [])
        XCTAssertEqual(ledger.droppedInsideGaps, 1)
        XCTAssertEqual(ledger.gaps, [0..<150])
    }

    func testOutOfOrderBatchIsAppliedInStartOrder() {
        var ledger = TranscriptLedger()
        ledger.apply(.finalized([word(100..<200, "b"), word(0..<100, "a")], through: 200), from: "x", heardThrough: 400)
        XCTAssertEqual(ledger.finalized.map(\.text), ["a", "b"])
        XCTAssertEqual(ledger.droppedDuplicates, 0)
    }

    func testAcceptedWordsTrimTheVolatileHypothesisEvenWithoutAThroughAdvance() {
        var ledger = TranscriptLedger()
        ledger.apply(.volatile([word(0..<100, "a"), word(100..<200, "b")]), from: "x", heardThrough: 200)
        ledger.apply(.finalized([word(0..<100, "a")], through: 0), from: "x", heardThrough: 200)
        XCTAssertEqual(ledger.watermark, 100)
        XCTAssertEqual(ledger.volatile.map(\.text), ["b"])
    }

    func testDeclaringAGapDropsTheVolatileWordsItCovers() {
        var ledger = TranscriptLedger()
        ledger.apply(.volatile([word(0..<100, "a"), word(300..<400, "b")]), from: "x", heardThrough: 400)
        ledger.declareGap(upTo: 200)
        XCTAssertEqual(ledger.volatile.map(\.text), ["b"])
    }

    func testThroughPastHeardAudioIsClamped() {
        var ledger = TranscriptLedger()
        let clamped = ledger.apply(.finalized([], through: 10_000), from: "x", heardThrough: 400)
        XCTAssertTrue(clamped)
        XCTAssertEqual(ledger.watermark, 400)
        XCTAssertFalse(ledger.apply(.finalized([], through: 400), from: "x", heardThrough: 400))
    }

    func testWordEndingPastHeardAudioOrEmptyIsMalformed() {
        var ledger = TranscriptLedger()
        ledger.apply(.finalized([word(0..<500), word(10..<10), word(-5..<3)], through: 0), from: "x", heardThrough: 400)
        XCTAssertTrue(ledger.finalized.isEmpty)
        XCTAssertEqual(ledger.droppedMalformed, 3)
        XCTAssertEqual(ledger.watermark, 0)
    }

    func testDeclaredGapsMergeWhenAdjacentAndIgnoreEndsBehindWatermark() {
        var ledger = TranscriptLedger()
        ledger.declareGap(upTo: 100)
        ledger.declareGap(upTo: 250)
        ledger.declareGap(upTo: 200)
        XCTAssertEqual(ledger.gaps, [0..<250])
        ledger.apply(.finalized([word(300..<400)], through: 400), from: "x", heardThrough: 400)
        ledger.declareGap(upTo: 500)
        XCTAssertEqual(ledger.gaps, [0..<250, 400..<500])
        XCTAssertEqual(ledger.watermark, 500)
    }

    func testVolatileHypothesisIsReplacedWholesaleAndTrimmedByWatermark() {
        var ledger = TranscriptLedger()
        ledger.apply(.volatile([word(200..<300, "b"), word(0..<100, "a")]), from: "x", heardThrough: 300)
        XCTAssertEqual(ledger.volatile.map(\.text), ["a", "b"], "sorted by position")
        ledger.apply(.finalized([word(0..<100, "a")], through: 150), from: "x", heardThrough: 300)
        XCTAssertEqual(ledger.volatile.map(\.text), ["b"])
        ledger.apply(.volatile([]), from: "x", heardThrough: 300)
        XCTAssertTrue(ledger.volatile.isEmpty)
    }
}

final class EngineRouterTests: XCTestCase {
    func testKeepsCallerOrderAndNamesEveryRejection() {
        let engines: [any TranscriptionEngine] = [
            engine("wrong-locale", caps: capabilities(locales: ["fr-FR"])),
            engine("no-asset", caps: capabilities(asset: true)),
            engine("too-big", caps: capabilities(memoryMB: 5000)),
            engine("hot", caps: capabilities(heavy: true)),
            engine("tired"),
            engine("ok-b"),
            engine("ok-a"),
        ]
        let conditions = DeviceConditions(availableMemoryMB: 1000, thermal: .serious, installedAssets: [])
        let decision = EngineRouter().route(engines, locale: "en-US", conditions: conditions, exhausted: ["tired"])
        XCTAssertEqual(decision.eligible, ["ok-b", "ok-a"])
        XCTAssertEqual(decision.rejected, [
            Rejection(engine: "wrong-locale", reason: .unsupportedLocale),
            Rejection(engine: "no-asset", reason: .assetNotInstalled),
            Rejection(engine: "too-big", reason: .insufficientMemory(requiredMB: 5000, availableMB: 1000)),
            Rejection(engine: "hot", reason: .thermalPressure(.serious)),
            Rejection(engine: "tired", reason: .failedTooOften),
        ])
    }

    func testHeavyEngineRunsAtTheCeilingButNotAboveIt() {
        let engines: [any TranscriptionEngine] = [engine("heavy", caps: capabilities(heavy: true))]
        let router = EngineRouter(heavyEngineThermalCeiling: .fair)
        let atCeiling = DeviceConditions(availableMemoryMB: 1000, thermal: .fair, installedAssets: [])
        XCTAssertEqual(router.route(engines, locale: "en-US", conditions: atCeiling, exhausted: []).eligible, ["heavy"])
        let above = DeviceConditions(availableMemoryMB: 1000, thermal: .serious, installedAssets: [])
        XCTAssertEqual(router.route(engines, locale: "en-US", conditions: above, exhausted: []).eligible, [])
    }

    func testInstalledAssetAndExactMemoryFitAreEligible() {
        let engines: [any TranscriptionEngine] = [engine("model", caps: capabilities(memoryMB: 1000, asset: true))]
        let conditions = DeviceConditions(availableMemoryMB: 1000, thermal: .nominal, installedAssets: ["model"])
        XCTAssertEqual(EngineRouter().route(engines, locale: "en-US", conditions: conditions, exhausted: []).eligible, ["model"])
    }
}

final class TranscriptAuditorTests: XCTestCase {
    private func token(_ range: Range<Int64>) -> TranscriptToken {
        TranscriptToken(range: range, text: "w", engine: "x")
    }

    func testStandaloneAuditChecksBoundsAndSettlementWithoutASnapshot() {
        let violations = TranscriptAuditor.audit(tokens: [token(0..<10), token(15..<30)], gaps: [10..<15], audioEnd: 20, settledThrough: 15)
        XCTAssertTrue(violations.contains(.tokenOutOfBounds(tokenIndex: 1)))
        XCTAssertTrue(violations.contains(.unsettledAudio(watermark: 15, audioEnd: 20)))
        XCTAssertEqual(TranscriptAuditor.audit(tokens: [token(0..<10)], gaps: [10..<20], audioEnd: 20, settledThrough: 20), [])
    }

    func testCleanTranscriptHasNoViolations() {
        XCTAssertEqual(TranscriptAuditor.audit(tokens: [token(0..<10), token(10..<20)], gaps: [20..<30, 40..<50]), [])
    }

    func testFlagsAFinishedSnapshotThatLeavesAudioUnsettled() {
        let snapshot = SessionSnapshot(
            state: .finished("x"), isFinished: true, finalized: [token(0..<10)], volatile: [], gaps: [],
            watermark: 10, audioEnd: 20, failovers: [], lastRouting: nil, droppedDuplicates: 0,
            droppedStraddling: 0, droppedInsideGaps: 0, acceptedAcrossSeam: 0, droppedMalformed: 0, clampedFinalizations: 0, overruns: 0, sourceDiscontinuities: 0)
        XCTAssertFalse(snapshot.isFullyAccounted)
        XCTAssertEqual(TranscriptAuditor.audit(snapshot), [.unsettledAudio(watermark: 10, audioEnd: 20)])
    }

    func testFlagsTokensAndGapsOutsideTheAcceptedAudio() {
        let snapshot = SessionSnapshot(
            state: .finished("x"), isFinished: true, finalized: [token(0..<10), token(15..<30)], volatile: [], gaps: [10..<15, 30..<40],
            watermark: 20, audioEnd: 20, failovers: [], lastRouting: nil, droppedDuplicates: 0,
            droppedStraddling: 0, droppedInsideGaps: 0, acceptedAcrossSeam: 0, droppedMalformed: 0, clampedFinalizations: 0, overruns: 0, sourceDiscontinuities: 0)
        let violations = TranscriptAuditor.audit(snapshot)
        XCTAssertTrue(violations.contains(.tokenOutOfBounds(tokenIndex: 1)))
        XCTAssertTrue(violations.contains(.gapOutOfBounds(gapIndex: 1)))
        XCTAssertFalse(violations.contains(.tokenOutOfBounds(tokenIndex: 0)))
        XCTAssertFalse(violations.contains(.gapOutOfBounds(gapIndex: 0)))
    }

    func testFlagsDuplicationDisorderGapOverlapAndOverlappingGaps() {
        let violations = TranscriptAuditor.audit(
            tokens: [token(0..<10), token(5..<15), token(2..<4), token(40..<45)],
            gaps: [30..<50, 35..<60])
        XCTAssertTrue(violations.contains(.duplicatedAudio(tokenIndex: 1)))
        XCTAssertTrue(violations.contains(.outOfOrder(tokenIndex: 2)))
        XCTAssertTrue(violations.contains(.tokenInsideGap(tokenIndex: 3)))
        XCTAssertTrue(violations.contains(.gapsNotDisjoint(gapIndex: 1)))
    }
}
