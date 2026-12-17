import XCTest
@testable import SpeechFailover

/// SplitMix64: a tiny seeded generator, so every failing case can be replayed from its seed.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

final class FailoverPropertyTests: XCTestCase {
    /// Random scripts, random engine chains (crashing on feed, failing to start, failing on finish,
    /// or healthy) with random finalization lags, random replay windows, pre-rolls and chunk sizes.
    /// Each engine hears the same sentence but may place every word boundary up to 100 frames
    /// away from the others (real engines never agree to the frame), so failovers exercise the
    /// seam rule, not just exact re-hearing.
    /// Hangs, timeouts and non-awaiting producers are covered by dedicated tests instead, because
    /// they need controlled timing. For every run:
    /// - every frame of audio is settled (`isFullyAccounted`) and the auditor finds nothing;
    /// - every transcript word is a real script word, at about its real position, and appears
    ///   at most once (nothing invented, nothing written twice);
    /// - every script word inside the audio that does not touch a declared gap appears in the
    ///   transcript (nothing silently missing).
    func testEveryRandomFailureScheduleSettlesAllAudioWithoutDuplicatesOrSilentLoss() async throws {
        var coverage = Coverage()
        for seed in UInt64(1)...500 {
            var rng = SplitMix64(state: seed)
            var words: [RecognizedWord] = []
            var cursor = Int64.random(in: 0...800, using: &rng)
            for index in 0..<Int.random(in: 3...25, using: &rng) {
                let length = Int64.random(in: 600...1500, using: &rng)
                words.append(RecognizedWord(range: cursor..<(cursor + length), text: "w\(index)"))
                cursor += length + Int64.random(in: 100...800, using: &rng)
            }
            let audioEnd = max(1, cursor + Int64.random(in: -1200...1500, using: &rng))

            var engines: [any TranscriptionEngine] = []
            for index in 0..<Int.random(in: 1...4, using: &rng) {
                var faults: [ScriptedEngine.Fault] = []
                switch Int.random(in: 0...4, using: &rng) {
                case 0: faults = [.throwsOnFeed(atFrame: Int64.random(in: 0...audioEnd, using: &rng))]
                case 1: faults = [.failsToStart]
                case 2: faults = [.throwsOnFinish]
                default: break
                }
                let jitter: Int64 = Bool.random(using: &rng) ? 100 : 0
                var heard: [RecognizedWord] = []
                for word in words {
                    let start = max(heard.last?.range.upperBound ?? 0, word.range.lowerBound + Int64.random(in: -jitter...jitter, using: &rng))
                    let end = max(start + 1, word.range.upperBound + Int64.random(in: -jitter...jitter, using: &rng))
                    heard.append(RecognizedWord(range: start..<end, text: word.text))
                }
                engines.append(ScriptedEngine(
                    id: EngineID("e\(index)"),
                    capabilities: EngineCapabilities(locales: ["en-US"], residentMemoryMB: 1, requiresInstalledAsset: false, isThermallyHeavy: false),
                    words: heard,
                    finalizationLag: Int64.random(in: 0...4000, using: &rng),
                    faults: faults))
            }
            let chunk = Int64.random(in: 100...3000, using: &rng)
            let policy = FailoverPolicy(
                maxFailovers: Int.random(in: 0...4, using: &rng),
                failuresPerEngine: Int.random(in: 1...2, using: &rng),
                callTimeout: .seconds(60),
                replayBufferFrames: Int64.random(in: chunk...20_000, using: &rng),
                replayPrerollFrames: Int64.random(in: 0...3000, using: &rng),
                seamToleranceFrames: 250)
            let session = try makeSession(engines, policy: policy)
            await session.start()
            try await feed(session, to: audioEnd, chunk: chunk)
            let snapshot = await session.finish()

            XCTAssertTrue(snapshot.isFullyAccounted, "seed \(seed)")
            XCTAssertEqual(TranscriptAuditor.audit(snapshot), [], "seed \(seed)")
            XCTAssertEqual(snapshot.droppedMalformed, 0, "seed \(seed)")
            XCTAssertEqual(snapshot.clampedFinalizations, 0, "seed \(seed)")
            let byText = Dictionary(uniqueKeysWithValues: words.map { ($0.text, $0.range) })
            for token in snapshot.finalized {
                let real = byText[token.text]
                XCTAssertTrue(real?.overlaps(token.range) == true, "seed \(seed): invented or misplaced word \(token)")
            }
            XCTAssertEqual(Set(snapshot.finalized.map(\.text)).count, snapshot.finalized.count, "seed \(seed): a word written twice")
            let transcribed = Set(snapshot.finalized.map(\.text))
            for word in words where word.range.upperBound + 100 <= audioEnd {
                // Any engine may have placed this word up to 100 frames either way.
                let reach = max(0, word.range.lowerBound - 100)..<(word.range.upperBound + 100)
                guard !snapshot.gaps.contains(where: { $0.overlaps(reach) }) else { continue }
                XCTAssertTrue(transcribed.contains(word.text), "seed \(seed): \(word.text) silently missing")
            }
            if !snapshot.failovers.isEmpty { coverage.failedOver += 1 }
            if snapshot.droppedDuplicates > 0 { coverage.deduplicated += 1 }
            if snapshot.acceptedAcrossSeam > 0 { coverage.seamAccepted += 1 }
            if snapshot.failovers.contains(where: { if case .replacedBy(_, _, let lost?) = $0.outcome { !lost.isEmpty } else { false } }) {
                coverage.lostToEviction += 1
            }
            if case .failed(.failoverBudgetExhausted) = snapshot.state { coverage.budgetStopped += 1 }
            if case .failed(.noEligibleEngine) = snapshot.state { coverage.noEngineLeft += 1 }
            if case .finished = snapshot.state, !snapshot.failovers.isEmpty { coverage.recovered += 1 }
        }
        // The properties above are only as strong as the schedules that reach them. Require that
        // the generator actually produced each interesting path many times.
        XCTAssertGreaterThanOrEqual(coverage.failedOver, 50, "\(coverage)")
        XCTAssertGreaterThanOrEqual(coverage.deduplicated, 20, "\(coverage)")
        XCTAssertGreaterThanOrEqual(coverage.seamAccepted, 10, "\(coverage)")
        print("property-test coverage over 500 seeds: \(coverage)")
        XCTAssertGreaterThanOrEqual(coverage.lostToEviction, 10, "\(coverage)")
        XCTAssertGreaterThanOrEqual(coverage.budgetStopped, 10, "\(coverage)")
        XCTAssertGreaterThanOrEqual(coverage.noEngineLeft, 10, "\(coverage)")
        XCTAssertGreaterThanOrEqual(coverage.recovered, 20, "\(coverage)")
    }

    private struct Coverage { var failedOver = 0, deduplicated = 0, seamAccepted = 0, lostToEviction = 0, budgetStopped = 0, noEngineLeft = 0, recovered = 0 }
}
