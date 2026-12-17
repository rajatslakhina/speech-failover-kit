/// The session transcript, built around one number: the **watermark**.
///
/// Everything before the watermark is settled. Each frame of it is either covered by a finalized
/// engine promise (words, or silence the engine declared final) or by a declared gap (audio the
/// session knows it lost). Nothing after the watermark is settled.
///
/// One rule keeps the transcript free of duplicates across failovers: **a finalized word is accepted
/// only if it starts at or after the watermark.** When a new engine replays audio the old engine
/// already finalized, the words it re-recognises start behind the watermark and are dropped and
/// counted, never appended twice. The rule also drops words an engine finalizes out of order.
///
/// Trade-off, chosen on purpose: a word that straddles the watermark (it began in audio that was
/// already settled) is dropped rather than half-kept. Dropping is visible in `droppedBehindWatermark`;
/// a duplicated word is not visible anywhere.
public struct TranscriptLedger: Sendable, Equatable {
    public private(set) var finalized: [TranscriptToken] = []
    public private(set) var volatile: [TranscriptToken] = []
    /// Disjoint, ascending ranges of audio the session lost. Adjacent gaps are merged.
    public private(set) var gaps: [Range<FramePosition>] = []
    public private(set) var watermark: FramePosition = 0
    /// Finalized words rejected because they start behind the watermark (replay duplicates,
    /// out-of-order finalization, or words straddling a declared gap).
    public private(set) var droppedBehindWatermark: Int = 0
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
                    droppedBehindWatermark = Saturating.increment(droppedBehindWatermark)
                    continue
                }
                finalized.append(TranscriptToken(range: word.range, text: word.text, engine: engine))
                watermark = word.range.upperBound
            }
            let clamped = through > heardThrough
            advance(to: min(through, heardThrough))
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

    private func isWellFormed(_ word: RecognizedWord, heardThrough: FramePosition) -> Bool {
        !word.range.isEmpty && word.range.lowerBound >= 0 && word.range.upperBound <= heardThrough
    }
}
