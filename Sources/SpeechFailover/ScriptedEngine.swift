/// A deterministic engine for tests and demos. It "recognises" a fixed script of words by audio
/// position: a word is heard once all of its frames have been fed, and finalized once the audio fed
/// is `finalizationLag` frames past it. Faults make it crash, hang or refuse to start at a chosen
/// frame, which is how the failover paths are exercised without a real model.
///
/// It is not a speech recogniser. Adapters for real engines implement `TranscriptionEngine` the
/// same way and are not part of this package.
public struct ScriptedEngine: TranscriptionEngine {
    public enum Fault: Sendable, Equatable {
        /// `makeStream` throws.
        case failsToStart
        /// The first `feed` of a chunk that ends after `atFrame` throws (and every one after it).
        case throwsOnFeed(atFrame: FramePosition)
        /// The first `feed` of a chunk that ends after `atFrame` never returns until cancelled.
        case hangsOnFeed(atFrame: FramePosition)
        /// `finish` throws.
        case throwsOnFinish
    }

    public let id: EngineID
    public let capabilities: EngineCapabilities
    public let words: [RecognizedWord]
    public let finalizationLag: Int64
    public let faults: [Fault]

    /// - Parameter words: the script. Sorted by start; words must not overlap.
    public init(id: EngineID, capabilities: EngineCapabilities, words: [RecognizedWord], finalizationLag: Int64, faults: [Fault] = []) {
        self.id = id
        self.capabilities = capabilities
        self.words = words.sorted { $0.range.lowerBound < $1.range.lowerBound }
        self.finalizationLag = max(0, finalizationLag)
        self.faults = faults
    }

    public func makeStream(locale: String) async throws -> any RecognitionStream {
        if faults.contains(.failsToStart) { throw ScriptedFault(message: "\(id) refused to start") }
        return ScriptedStream(id: id, words: words, lag: finalizationLag, faults: faults)
    }
}

public struct ScriptedFault: Error, Equatable, Sendable, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

actor ScriptedStream: RecognitionStream {
    private let id: EngineID
    private let words: [RecognizedWord]
    private let lag: Int64
    private let faults: [ScriptedEngine.Fault]
    /// Start of the first chunk this stream heard. A replacement stream starts mid-session and
    /// knows nothing about words that began before it.
    private var firstHeard: FramePosition?
    private var heardThrough: FramePosition = 0
    private var finalizedThrough: FramePosition = 0

    init(id: EngineID, words: [RecognizedWord], lag: Int64, faults: [ScriptedEngine.Fault]) {
        self.id = id
        self.words = words
        self.lag = lag
        self.faults = faults
    }

    func feed(_ chunk: AudioChunk) async throws -> [RecognitionEvent] {
        for fault in faults {
            switch fault {
            case .throwsOnFeed(let frame) where chunk.end > frame:
                throw ScriptedFault(message: "\(id) crashed at frame \(frame)")
            case .hangsOnFeed(let frame) where chunk.end > frame:
                try await Task.sleep(for: .seconds(86_400)) // throws CancellationError when timed out
                throw ScriptedFault(message: "\(id) hung at frame \(frame)")
            default:
                continue
            }
        }
        if firstHeard == nil { firstHeard = chunk.start }
        heardThrough = max(heardThrough, chunk.end)
        // Both operands are >= 0, so the subtraction cannot overflow.
        return events(finalizingThrough: max(finalizedThrough, heardThrough - lag))
    }

    func finish() async throws -> [RecognitionEvent] {
        if faults.contains(.throwsOnFinish) { throw ScriptedFault(message: "\(id) failed to finish") }
        return events(finalizingThrough: heardThrough)
    }

    private func events(finalizingThrough target: FramePosition) -> [RecognitionEvent] {
        let known = words.filter { $0.range.lowerBound >= (firstHeard ?? 0) }
        // A real engine never declares the middle of a word final; cut `through` back to the start
        // of any word still in progress at `target`.
        var through = target
        if let straddling = known.first(where: { $0.range.lowerBound < target && $0.range.upperBound > target }) {
            through = straddling.range.lowerBound
        }
        through = max(through, finalizedThrough)
        let newlyFinal = known.filter {
            $0.range.lowerBound >= finalizedThrough && $0.range.upperBound <= through
        }
        let hypothesis = known.filter {
            $0.range.lowerBound >= through && $0.range.upperBound <= heardThrough
        }
        var events: [RecognitionEvent] = []
        if through > finalizedThrough || !newlyFinal.isEmpty {
            events.append(.finalized(newlyFinal, through: through))
        }
        events.append(.volatile(hypothesis))
        finalizedThrough = through
        return events
    }
}
