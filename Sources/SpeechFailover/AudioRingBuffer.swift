/// The last few seconds of audio, kept so a replacement engine can re-hear what the failed engine
/// had not finalized yet.
///
/// Memory is bounded by `capacityFrames`: appending evicts the oldest whole chunks until the
/// retained audio fits. Eviction is the only way audio leaves the buffer, and the buffer remembers
/// how far it has evicted (`evictedThrough`) so the session can tell "evicted before anyone heard
/// it" apart from "never existed" and declare the first as a gap.
public struct AudioRingBuffer: Sendable {
    public let capacityFrames: Int64
    /// End of the newest accepted chunk; the next chunk must start at or after this.
    public private(set) var end: FramePosition = 0
    /// End of the newest evicted chunk. Audio before this position is gone.
    public private(set) var evictedThrough: FramePosition = 0
    /// Frames currently retained. Always `<= capacityFrames`.
    public private(set) var retainedFrames: Int64 = 0
    /// How many accepted chunks started after the previous chunk's end (the source skipped audio).
    public private(set) var discontinuities: Int = 0

    // Chunks live in `storage[head...]`. Evicting advances `head` (O(1)); the array is compacted
    // once the dead prefix is at least half of it, so each chunk is moved O(1) times amortised.
    private var storage: [AudioChunk] = []
    private var head: Int = 0

    public init(capacityFrames: Int64) throws {
        guard capacityFrames > 0 else {
            throw SpeechFailoverError.invalidConfiguration("capacityFrames must be > 0")
        }
        self.capacityFrames = capacityFrames
    }

    /// Start of the oldest retained chunk, or `end` if nothing is retained.
    public var oldestRetained: FramePosition {
        head < storage.count ? storage[head].start : end
    }

    public var retainedChunkCount: Int { storage.count - head }

    /// Accepts the next chunk, evicting old audio to stay within capacity.
    public mutating func append(_ chunk: AudioChunk) throws {
        guard chunk.start >= end else {
            throw SpeechFailoverError.overlappingAudio(expectedAtLeast: end, got: chunk.start)
        }
        guard chunk.frameCount <= capacityFrames else {
            throw SpeechFailoverError.chunkLargerThanBuffer(frameCount: chunk.frameCount, capacity: capacityFrames)
        }
        if chunk.start > end { discontinuities = Saturating.increment(discontinuities) }
        // Cannot overflow: both terms are <= capacityFrames, and capacityFrames <= Int64.max.
        while retainedFrames > capacityFrames - chunk.frameCount, head < storage.count {
            let evicted = storage[head]
            head += 1
            retainedFrames -= evicted.frameCount
            evictedThrough = evicted.end
        }
        if head > 0, head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
        storage.append(chunk)
        retainedFrames += chunk.frameCount
        end = chunk.end
    }

    /// The first retained chunk that ends after `position`: the next thing to feed an engine that
    /// has heard everything before `position`. `nil` if no retained chunk ends after it.
    public func firstChunk(endingAfter position: FramePosition) -> AudioChunk? {
        // Retained chunks are ascending and disjoint, so `end` is ascending: binary search.
        var low = head
        var high = storage.count
        while low < high {
            let mid = low + (high - low) / 2
            if storage[mid].end > position { high = mid } else { low = mid + 1 }
        }
        return low < storage.count ? storage[low] : nil
    }
}
