/// The session transcript, built around one number: the **watermark**.
///
/// Everything before the watermark is settled. Each frame of it is either covered by a finalized
/// engine promise (words, or silence the engine declared final) or by a declared gap (audio the
/// session knows it lost). Nothing after the watermark is settled.
///
/// One rule keeps the transcript free of duplicates across failovers: **a finalized word is accepted
/// only if it starts at or after the watermark.** When a new engine replays audio the old engine
/// already finalized, the words it re-recognises start behind the watermark and are dropped and
/// counted, never appended twice. Every drop is counted under the reason it happened:
///
/// - `droppedDuplicates`: the word lies wholly before the watermark, outside any gap. Audio that
///   is already transcribed, heard again (pre-roll, chunk-granular replay, or an out-of-order
///   engine).
/// - `droppedStraddling`: the word starts before the watermark and ends after it. This happens
///   only if an engine's `through` promise fell inside a word it had not finalized, which breaks
///   the engine contract on `RecognitionEvent.finalized`. The word is dropped whole rather than
///   half-kept; it is the one case where a spoken word can be missing without a declared gap,
///   which is why it has its own counter.
/// - `droppedInsideGaps`: the word overlaps audio already declared lost.
public struct TranscriptLedger: Sendable, Equatable {
    public private(set) var finalized: [TranscriptToken] = []
    public private(set) var volatile: [TranscriptToken] = []
    /// Disjoint, ascending ranges of audio the session lost. Adjacent gaps are merged.
    public private(set) var gaps: [Range<FramePosition>] = []
    public private(set) var watermark: FramePosition = 0
    public private(set) var droppedDuplicates: Int = 0
    public private(set) var droppedStraddling: Int = 0
    public private(set) var droppedInsideGaps: Int = 0
    /// Words rejected because their range is empty, starts before frame 0, or ends after the
    /// audio the engine has heard.
    public private(set) var droppedMalformed: Int = 0

    public init() {}

    /// Applies one engine event. `heardThrough` is the end of the audio the session has fed this
    /// engine; an engine cannot finalize audio it has not heard, so a `through` past it is clamped.
    /// Returns `true` if the event's `through` had to be clamped.
    @discardableResult
    public mutating func apply(_ event: RecognitionEvent, from engine: EngineID, heardThrough: FramePosition) -> Bool {
        switch event {
        case .volatile(let words):
            volatile = words
                .filter { isWellFormed($0, heardThrough: heardThrough) && $0.range.lowerBound >= watermark }
                .sorted { $0.range.lowerBound < $1.range.lowerBound }
                .map { TranscriptToken(range: $0.range, text: $0.text, engine: engine) }
            return false
        case .finalized(let words, let through):
            for word in words {
                guard isWellFormed(word, heardThrough: heardThrough) else {
                    droppedMalformed = Saturating.increment(droppedMalformed)
                    continue
                }
                guard word.range.lowerBound >= watermark else {
                    if overlapsGap(word.range) {
                        droppedInsideGaps = Saturating.increment(droppedInsideGaps)
                    } else if word.range.upperBound > watermark {
                        droppedStraddling = Saturating.increment(droppedStraddling)
                    } else {
                        droppedDuplicates = Saturating.increment(droppedDuplicates)
                    }
                    continue
                }
                finalized.append(TranscriptToken(range: word.range, text: word.text, engine: engine))
                watermark = word.range.upperBound
            }
            let clamped = through > heardThrough
            advance(to: min(through, heardThrough))
            // Accepted words can move the watermark without `advance`; trim the hypothesis too.
            volatile.removeAll { $0.range.lowerBound < watermark }
            return clamped
        }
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
        volatile.removeAll { $0.range.lowerBound < watermark }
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
