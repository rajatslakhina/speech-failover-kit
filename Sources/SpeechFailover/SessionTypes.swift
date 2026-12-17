/// Failover limits. `callTimeout` and `startTimeout` are wall-clock limits; the frame settings are
/// lengths of audio; the rest are counts of events.
public struct FailoverPolicy: Sendable, Equatable {
    /// How many times one session may replace a failed engine. An engine that fails to start
    /// counts as a failure too. When the allowance is used up the session stops recognising and
    /// declares the rest of the audio lost, instead of cycling through broken engines forever.
    public var maxFailovers: Int
    /// How many failures one engine may have in a session before the router stops choosing it.
    public var failuresPerEngine: Int
    /// The longest a `feed` or `finish` call may take. A call that runs longer is treated as a
    /// failure, so a hung engine fails over like a crashed one.
    public var callTimeout: Duration
    /// The longest `makeStream` may take. Separate from `callTimeout` because starting an engine
    /// can mean loading a model, which takes far longer than recognising a chunk.
    public var startTimeout: Duration
    /// How far a word crossing the watermark after a failover may overlap the last transcribed word
    /// and still count as a new word (further capped at half that word's length; see
    /// `TranscriptLedger`). Choose it above the boundary disagreement between your engines, with
    /// tolerance + disagreement below your shortest word.
    public var seamToleranceFrames: Int64
    /// How much audio is kept for replay. Audio a failed engine had heard but not finalized can be
    /// replayed only if it is still inside this window; older audio is declared lost.
    public var replayBufferFrames: Int64
    /// Audio already finalized that a replacement engine hears again before the first unsettled
    /// frame, so it starts with acoustic context instead of cold at a word boundary. Words it
    /// re-recognises in the pre-roll are dropped by the watermark rule; that is the price, and it
    /// is why the rule exists. Limited by what the replay buffer still holds.
    public var replayPrerollFrames: Int64

    /// The defaults assume 16 kHz audio: 10 s of replay buffer, 0.5 s of pre-roll, 50 ms of seam
    /// tolerance.
    public init(maxFailovers: Int = 3, failuresPerEngine: Int = 1, callTimeout: Duration = .seconds(2), startTimeout: Duration = .seconds(15), replayBufferFrames: Int64 = 16_000 * 10, replayPrerollFrames: Int64 = 8_000, seamToleranceFrames: Int64 = 800) {
        self.maxFailovers = maxFailovers
        self.failuresPerEngine = failuresPerEngine
        self.callTimeout = callTimeout
        self.startTimeout = startTimeout
        self.replayBufferFrames = replayBufferFrames
        self.replayPrerollFrames = replayPrerollFrames
        self.seamToleranceFrames = seamToleranceFrames
    }

    func validate() throws {
        guard maxFailovers >= 0 else { throw SpeechFailoverError.invalidConfiguration("maxFailovers must be >= 0") }
        guard failuresPerEngine >= 1 else { throw SpeechFailoverError.invalidConfiguration("failuresPerEngine must be >= 1") }
        // The upper bound keeps the default timer's clock arithmetic far from overflow.
        guard callTimeout > .zero, callTimeout <= .seconds(86_400) else {
            throw SpeechFailoverError.invalidConfiguration("callTimeout must be > 0 and at most one day")
        }
        guard startTimeout > .zero, startTimeout <= .seconds(86_400) else {
            throw SpeechFailoverError.invalidConfiguration("startTimeout must be > 0 and at most one day")
        }
        guard replayBufferFrames > 0 else { throw SpeechFailoverError.invalidConfiguration("replayBufferFrames must be > 0") }
        guard replayPrerollFrames >= 0 else { throw SpeechFailoverError.invalidConfiguration("replayPrerollFrames must be >= 0") }
        guard seamToleranceFrames >= 0 else { throw SpeechFailoverError.invalidConfiguration("seamToleranceFrames must be >= 0") }
    }
}

public enum EngineCall: String, Sendable, Equatable {
    case start, feed, finish
}

public struct FailureCause: Sendable, Equatable {
    public let call: EngineCall
    public let timedOut: Bool
    /// `String(describing:)` of the error the engine threw.
    public let message: String
    /// For a failed `feed`, the audio of the chunk being fed. `nil` for `start` and `finish`.
    public let during: Range<FramePosition>?

    init(call: EngineCall, error: any Error, during: Range<FramePosition>?) {
        self.call = call
        self.timedOut = (error as? SpeechFailoverError) == .timedOut
        self.message = String(describing: error)
        self.during = during
    }
}

public enum TerminalReason: Sendable, Equatable {
    /// `finish()` was called on a session that was never started.
    case notStarted
    /// No engine passed routing (locale, asset, memory, thermal, failure allowance).
    case noEligibleEngine
    /// `FailoverPolicy.maxFailovers` was used up.
    case failoverBudgetExhausted
    /// `cancel()` was called.
    case cancelled
}

/// What happened after an engine failed. Each failure gets exactly one record; a failure whose
/// replacement was still starting when the session was cancelled is recorded as
/// `recognitionStopped(.cancelled)`.
public enum FailoverOutcome: Sendable, Equatable {
    /// `replacement` started and re-heard audio from `replayFrom`: the start of the buffered
    /// chunk containing max(oldest buffered frame, watermark − pre-roll). `lostToEviction` is the audio the failed engine
    /// had not finalized that had already left the replay buffer.
    case replacedBy(EngineID, replayFrom: FramePosition, lostToEviction: Range<FramePosition>?)
    /// The next engine chosen failed to start; its own failure has its own record.
    case replacementFailedToStart(EngineID)
    /// Recognition stopped. The rest of the audio is declared lost.
    case recognitionStopped(TerminalReason)
}

public struct FailoverRecord: Sendable, Equatable {
    public let failed: EngineID
    public let cause: FailureCause
    /// End of the audio accepted when the failure was handled.
    public let audioEnd: FramePosition
    public let outcome: FailoverOutcome
}

public enum SessionState: Sendable, Equatable {
    case idle
    case running(EngineID)
    /// `from` failed; the session is choosing and starting its replacement.
    case switching(from: EngineID)
    case finished(EngineID)
    case failed(TerminalReason)
}

/// A consistent copy of the session, taken in one actor turn.
public struct SessionSnapshot: Sendable, Equatable {
    public let state: SessionState
    /// `finish()` has completed. After this nothing in the snapshot changes.
    public let isFinished: Bool
    public let finalized: [TranscriptToken]
    public let volatile: [TranscriptToken]
    public let gaps: [Range<FramePosition>]
    public let watermark: FramePosition
    /// End of all audio accepted by `ingest`.
    public let audioEnd: FramePosition
    public let failovers: [FailoverRecord]
    /// The most recent routing decision (made at start and at each failover).
    public let lastRouting: RoutingDecision?
    /// Finalized words dropped, by reason; see `TranscriptLedger`.
    public let droppedDuplicates: Int
    public let droppedStraddling: Int
    public let droppedInsideGaps: Int
    public let acceptedAcrossSeam: Int
    public let droppedMalformed: Int
    /// Finalization promises clamped because they claimed audio the engine had not heard.
    public let clampedFinalizations: Int
    /// Times audio was evicted from the replay buffer before any engine heard it.
    public let overruns: Int
    public let sourceDiscontinuities: Int

    /// The books close: once finished, every frame of accepted audio is covered by an engine's
    /// finalization promise or by a declared gap. `finish()` establishes this by construction (it
    /// declares whatever is left as lost), so it is a postcondition, not a detector: it says
    /// nothing is unaccounted, and `gaps` say how much was lost. It cannot see a word an engine
    /// promised past without ever emitting it; the package's property test checks that.
    public var isFullyAccounted: Bool { isFinished && watermark == audioEnd }

    /// Failures after which another engine took over.
    public var engineSwitches: Int {
        failovers.filter { if case .replacedBy = $0.outcome { true } else { false } }.count
    }

    /// Total frames declared lost.
    public var lostFrames: Int64 {
        // Gaps are disjoint and lie inside [0, audioEnd), so the sum cannot exceed audioEnd.
        gaps.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }
}
