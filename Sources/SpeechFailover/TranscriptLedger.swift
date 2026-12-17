/// The session transcript, built around one number: the **watermark**.
///
/// Everything before the watermark is settled. Each frame of it is either covered by a finalized
/// engine promise (words, or silence the engine declared final) or by a declared gap (audio the
/// session knows it lost). Nothing after the watermark is settled.
///
/// The rules that keep the transcript free of duplicates across failovers, applied to each
/// finalized word in start order:
///
/// 1. **A word that starts at or after the watermark is accepted.**
/// 2. A word that lies wholly behind the watermark is audio already settled, heard again (pre-roll,
///    chunk-granular replay, an engine finalizing out of order): dropped, `droppedDuplicates`.
///    If it touches a declared gap instead, it is `droppedInsideGaps`.
/// 3. A word that **crosses** the watermark is the seam case. Two honest engines rarely agree on
///    word boundaries to the frame, so a replacement often reports the first unsettled word
///    starting a little before the old engine's promise ended. Its overlap with the last
///    transcribed word decides what it is:
///    - at most `min(seamToleranceFrames, half that word's length)`: a **new word**. Accepted,
///      its start clamped to the end of that word so no audio is covered twice
///      (`acceptedAcrossSeam`). The half-length cap means a re-heard word cannot pass as new,
///      however short it is, provided the engines place its boundaries less than half its
///      length apart (guaranteed when tolerance + disagreement is below the shortest word).
///    - more than that: the **same word heard again**, with a later end, or merged with what
///      follows. Dropped. If the part past the watermark is no longer than
///      `seamToleranceFrames` (too short to hold a word) it is a plain repeat
///      (`droppedDuplicates`); otherwise that audio is **declared lost** (`droppedStraddling`),
///      so whatever else the word contained is never silently missing.
///    A crossing word that touches a declared gap is dropped (`droppedInsideGaps`) and its tail
///    past the watermark declared lost too.
///
/// So every drop either repeats audio already in the transcript, or sits in audio declared lost,
/// apart from a tail no longer than `seamToleranceFrames` (and words rejected as malformed,
/// counted in `droppedMalformed`).
public struct TranscriptLedger: Sendable, Equatable {
    public private(set) var finalized: [TranscriptToken] = []
    public private(set) var volatile: [TranscriptToken] = []
    /// Disjoint, ascending ranges of audio the session lost. Adjacent gaps are merged.
    public private(set) var gaps: [Range<FramePosition>] = []
    public private(set) var watermark: FramePosition = 0
    public private(set) var droppedDuplicates: Int = 0
    public private(set) var droppedStraddling: Int = 0
    public private(set) var droppedInsideGaps: Int = 0
    /// Words that crossed the watermark and were accepted with their start clamped (rule 3).
    public private(set) var acceptedAcrossSeam: Int = 0
    /// How far a word crossing the watermark may overlap the last transcribed word and still be
    /// treated as a new word (further capped at half that word's length), and the longest tail
    /// past the watermark a repeated word may have without its audio being declared lost.
    public let seamToleranceFrames: Int64
    /// Words rejected because their range is empty, starts before frame 0, or ends after the
    /// audio the engine has heard.
    public private(set) var droppedMalformed: Int = 0

    public init(seamToleranceFrames: Int64 = 0) {
        self.seamToleranceFrames = max(0, seamToleranceFrames)
    }

    /// Applies one engine event. `heardThrough` is the end of the audio the session has fed this
    /// engine; an engine cannot finalize audio it has not heard, so a `through` past it is clamped.
    /// Returns `true` if the event's `through` had to be clamped.
    @discardableResult
    public mutating func apply(_ event: RecognitionEvent, from engine: EngineID, heardThrough: FramePosition) -> Bool {
        switch event {
        case .volatile(let words):
            volatile = words
                .filter { isWellFormed($0, heardThrough: heardThrough) }
                .sorted { $0.range.lowerBound < $1.range.lowerBound }
                .map { TranscriptToken(range: $0.range, text: $0.text, engine: engine) }
            trimVolatile()
            return false
        case .finalized(let words, let through):
            // Engines report in order, but one that does not must not lose words to rule 2.
            for word in words.sorted(by: { $0.range.lowerBound < $1.range.lowerBound }) {
                guard isWellFormed(word, heardThrough: heardThrough) else {
                    droppedMalformed = Saturating.increment(droppedMalformed)
                    continue
                }
                if word.range.lowerBound >= watermark {
                    accept(word.range, word, engine)
                } else if overlapsGap(word.range) {
                    droppedInsideGaps = Saturating.increment(droppedInsideGaps)
                    declareGap(upTo: word.range.upperBound) // no-op unless it crosses the watermark
                } else if word.range.upperBound <= watermark {
                    droppedDuplicates = Saturating.increment(droppedDuplicates)
                } else {
                    // Both values are in [0, Int64.max], so the subtraction cannot overflow.
                    let previous = finalized.last?.range ?? 0..<0
                    let allowance = min(seamToleranceFrames, (previous.upperBound - previous.lowerBound) / 2)
                    if previous.upperBound - word.range.lowerBound <= allowance {
                        // previous.upperBound <= watermark < upperBound: the clamped range is not empty.
                        accept(max(word.range.lowerBound, previous.upperBound)..<word.range.upperBound, word, engine)
                        acceptedAcrossSeam = Saturating.increment(acceptedAcrossSeam)
                    } else if word.range.upperBound - watermark <= seamToleranceFrames {
                        droppedDuplicates = Saturating.increment(droppedDuplicates)
                    } else {
                        droppedStraddling = Saturating.increment(droppedStraddling)
                        declareGap(upTo: word.range.upperBound)
                    }
                }
            }
            let clamped = through > heardThrough
            advance(to: min(through, heardThrough))
            // Accepted words can move the watermark without `advance`; trim the hypothesis too.
            trimVolatile()
            return clamped
        }
    }

    private mutating func accept(_ range: Range<FramePosition>, _ word: RecognizedWord, _ engine: EngineID) {
        finalized.append(TranscriptToken(range: range, text: word.text, engine: engine))
        watermark = range.upperBound
    }

    /// Declares `[watermark, end)` lost and moves the watermark to `end`. Does nothing if `end` is
    /// not past the watermark. Unfinalized words in that range are lost with it.
    public mutating func declareGap(upTo end: FramePosition) {
        guard end > watermark else { return }
        if let last = gaps.last, last.upperBound == watermark {
            gaps[gaps.count - 1] = last.lowerBound..<end
        } else {
            gaps.append(watermark..<end)
        }
        advance(to: end)
    }

    /// Drops the volatile hypothesis (used when the engine that produced it goes away).
    public mutating func clearVolatile() {
        volatile = []
    }

    private mutating func advance(to position: FramePosition) {
        guard position > watermark else { return }
        watermark = position
        trimVolatile()
    }

    /// Keeps the volatile words that reach past the watermark, with any start behind it clamped
    /// to it, so the replacement's first guess at the seam is still shown.
    private mutating func trimVolatile() {
        volatile = volatile.compactMap { token in
            guard token.range.upperBound > watermark else { return nil }
            guard token.range.lowerBound < watermark else { return token }
            return TranscriptToken(range: watermark..<token.range.upperBound, text: token.text, engine: token.engine)
        }
    }

    /// Gaps are ascending and disjoint, so scan from the newest and stop at the first gap that
    /// ends before the word starts.
    private func overlapsGap(_ range: Range<FramePosition>) -> Bool {
        for gap in gaps.reversed() {
            if gap.upperBound <= range.lowerBound { return false }
            if gap.overlaps(range) { return true }
        }
        return false
    }

    private func isWellFormed(_ word: RecognizedWord, heardThrough: FramePosition) -> Bool {
        !word.range.isEmpty && word.range.lowerBound >= 0 && word.range.upperBound <= heardThrough
    }
}
