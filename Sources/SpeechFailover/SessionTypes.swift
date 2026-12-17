/// Failover limits. Every limit is a number of events, not of time, except `callTimeout`.
public struct FailoverPolicy: Sendable, Equatable {
    /// How many times one session may replace a failed engine. An engine that fails to start
    /// counts as a failure too. When the allowance is used up the session stops recognising and
    /// declares the rest of the audio lost, instead of cycling through broken engines forever.
    public var maxFailovers: Int
    /// How many failures one engine may have in a session before the router stops choosing it.
    public var failuresPerEngine: Int
    /// The longest any single engine call (`makeStream`, `feed`, `finish`) may take. A call that
    /// runs longer is treated as a failure, so a hung engine fails over like a crashed one.
    public var callTimeout: Duration
    /// How much audio is kept for replay. Audio a failed engine had heard but not finalized can be
    /// replayed only if it is still inside this window; older audio is declared lost.
    public var replayBufferFrames: Int64
    /// Audio already finalized that a replacement engine hears again before the first unsettled
    /// frame, so it starts with acoustic context instead of cold at a word boundary. Words it
    /// re-recognises in the pre-roll are dropped by the watermark rule; that is the price, and it
    /// is why the rule exists. Limited by what the replay buffer still holds.
    public var replayPrerollFrames: Int64

    /// The defaults assume 16 kHz audio: 10 s of replay buffer and 0.5 s of pre-roll.
    public init(maxFailovers: Int = 3, failuresPerEngine: Int = 1, callTimeout: Duration = .seconds(2), replayBufferFrames: Int64 = 16_000 * 10, replayPrerollFrames: Int64 = 8_000) {
        self.maxFailovers = maxFailovers
        self.failuresPerEngine = failuresPerEngine
        self.callTimeout = callTimeout
        self.replayBufferFrames = replayBufferFrames
        self.replayPrerollFrames = replayPrerollFrames
    }

    func validate() throws {
        guard maxFailovers >= 0 else { throw SpeechFailoverError.invalidConfiguration("maxFailovers must be >= 0") }
        guard failuresPerEngine >= 1 else { throw SpeechFailoverError.invalidConfiguration("failuresPerEngine must be >= 1") }
        guard callTimeout > .zero else { throw SpeechFailoverError.invalidConfiguration("callTimeout must be > 0") }
        guard replayBufferFrames > 0 else { throw SpeechFailoverError.invalidConfiguration("replayBufferFrames must be > 0") }
        guard replayPrerollFrames >= 0 else { throw SpeechFailoverError.invalidConfiguration("replayPrerollFrames must be >= 0") }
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

    init(call: EngineCall, error: any Error) {
        self.call = call
        self.timedOut = (error as? SpeechFailoverError) == .timedOut
        self.message = String(describing: error)
    }
}

public enum TerminalReason: Sendable, Equatable {
    /// `finish()` was called on a session that was never started.
    case notStarted
    /// No engine passed routing (locale, asset, memory, thermal, failure allowance).
    case noEligibleEngine
    /// `FailoverPolicy.maxFailovers` was used up.
    case failoverBudgetExhausted
}

/// What happened after an engine failed. Each failure gets exactly one record.
public enum FailoverOutcome: Sendable, Equatable {
    /// `replacement` started and re-heard audio from `replayFrom`: the start of the buffered chunk
    /// containing the first unsettled frame minus the pre-roll (or the oldest buffered frame). `lostToEviction` is the audio the failed engine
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
    public let droppedBehindWatermark: Int
    public let droppedMalformed: Int
    /// Finalization promises clamped because they claimed audio the engine had not heard.
    public let clampedFinalizations: Int
    /// Times audio was evicted from the replay buffer before the engine heard it.
    public let overruns: Int
    public let sourceDiscontinuities: Int

    /// The session's central guarantee, checkable by the caller: once finished, every frame of
    /// accepted audio is settled, as a finalized promise or as a declared gap.
    public var isFullyAccounted: Bool { isFinished && watermark == audioEnd }

    /// Total frames declared lost.
    public var lostFrames: Int64 {
        // Gaps are disjoint and lie inside [0, audioEnd), so the sum cannot exceed audioEnd.
        gaps.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
    }
}
