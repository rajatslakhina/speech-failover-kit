/// A position in the session's audio, counted in frames (samples per channel) from the start of the
/// session. `Int64` rather than `Int` so the arithmetic is the same on every platform: at 48 kHz an
/// `Int64` covers about six million years of audio.
public typealias FramePosition = Int64

/// Names one engine inside a session. Two engines in the same session may not share an ID.
public struct EngineID: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
    public var description: String { rawValue }
}

/// Everything the library can reject. Engine failures are not errors to the caller: the session
/// handles them by failing over, and reports them in `SessionSnapshot.failovers`.
public enum SpeechFailoverError: Error, Equatable, Sendable {
    /// A chunk must start at or after frame 0 and contain at least one frame.
    case invalidChunk(start: FramePosition, frameCount: Int64)
    /// `start + frameCount` would not fit in a `FramePosition`.
    case chunkOverflow(start: FramePosition, frameCount: Int64)
    /// A chunk carried samples, but not one sample per frame.
    case sampleCountMismatch(frameCount: Int64, sampleCount: Int)
    /// Audio must arrive in order. This chunk starts before the end of audio already accepted.
    case overlappingAudio(expectedAtLeast: FramePosition, got: FramePosition)
    /// One chunk is longer than the whole replay buffer, so it could never be replayed.
    case chunkLargerThanBuffer(frameCount: Int64, capacity: Int64)
    /// A policy or buffer setting is out of range. The associated text names the setting.
    case invalidConfiguration(String)
    /// The same `EngineID` was given to two engines.
    case duplicateEngineID(EngineID)
    /// `ingest` was called after `finish`.
    case sessionClosed
    /// An engine call did not complete in time: `feed` or `finish` before
    /// `FailoverPolicy.callTimeout`, or `makeStream` before `FailoverPolicy.startTimeout`.
    case timedOut
}

/// Validated audio. The samples are optional so a test or a scripted engine can describe audio by
/// position alone; a real adapter passes PCM samples, one per frame.
public struct AudioChunk: Sendable, Equatable {
    public let start: FramePosition
    public let frameCount: Int64
    public let samples: [Float]
    /// `start + frameCount`. Cannot overflow: the initializers reject any chunk where it would.
    public let end: FramePosition

    /// A chunk described by position only (no PCM payload).
    public init(start: FramePosition, frameCount: Int64) throws {
        try self.init(start: start, frameCount: frameCount, samples: [])
    }

    /// A chunk of PCM samples, one per frame.
    public init(start: FramePosition, samples: [Float]) throws {
        try self.init(start: start, frameCount: Int64(samples.count), samples: samples)
    }

    private init(start: FramePosition, frameCount: Int64, samples: [Float]) throws {
        guard start >= 0, frameCount > 0 else {
            throw SpeechFailoverError.invalidChunk(start: start, frameCount: frameCount)
        }
        let (sum, overflow) = start.addingReportingOverflow(frameCount)
        guard !overflow else { throw SpeechFailoverError.chunkOverflow(start: start, frameCount: frameCount) }
        guard samples.isEmpty || Int64(samples.count) == frameCount else {
            throw SpeechFailoverError.sampleCountMismatch(frameCount: frameCount, sampleCount: samples.count)
        }
        self.start = start
        self.frameCount = frameCount
        self.samples = samples
        self.end = sum
    }
}

/// One word as an engine reports it: the audio it covers and its text.
public struct RecognizedWord: Sendable, Equatable, Hashable {
    public let range: Range<FramePosition>
    public let text: String
    public init(range: Range<FramePosition>, text: String) {
        self.range = range
        self.text = text
    }
}

/// What an engine reports after hearing audio. This is the shape `SpeechAnalyzer`-style engines
/// already have: a volatile hypothesis that may still change, and finalized results that may not.
public enum RecognitionEvent: Sendable, Equatable {
    /// The engine's whole current guess for audio it has not finalized. Each `volatile` event
    /// replaces the previous one; it is for display only and never becomes part of the transcript.
    case volatile([RecognizedWord])
    /// Words the engine will never change, plus `through`: the engine promises that all audio
    /// before `through` is final, including silence that produced no words. `through` is what
    /// lets the session tell "nothing was said" apart from "nothing was recognised".
    ///
    /// `through` should not fall inside a word the engine has not finalized yet. If it does (or a
    /// replacement engine places a word boundary differently), the word later crosses the
    /// watermark and is handled by the ledger's seam rule: accepted with its start clamped, or
    /// dropped with its audio declared lost. It is never silently missing.
    case finalized([RecognizedWord], through: FramePosition)
}

/// A word in the session transcript, labelled with the engine that finalized it.
public struct TranscriptToken: Sendable, Equatable, Hashable {
    public let range: Range<FramePosition>
    public let text: String
    public let engine: EngineID
    public init(range: Range<FramePosition>, text: String, engine: EngineID) {
        self.range = range
        self.text = text
        self.engine = engine
    }
}

/// Counter arithmetic that cannot trap.
enum Saturating {
    static func increment(_ value: Int) -> Int {
        value == .max ? .max : value + 1
    }
}
