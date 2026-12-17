/// An independent check of a transcript's structure, re-derived from the output alone so it can be
/// pointed at any transcript (this library's, a naive concatenation, a server's): pass tokens,
/// gaps and the audio length to `audit(tokens:gaps:audioEnd:settledThrough:)`. It checks
/// ordering, overlap (the same audio written into the transcript twice), empty or out-of-range spans, gap
/// disjointness and, for a finished session, that all audio is settled. It cannot tell whether a
/// word that was spoken is missing; that needs ground truth, which the package's property test has.
public enum TranscriptViolation: Sendable, Equatable {
    /// Token `index` overlaps the token before it: the same audio was written into the transcript twice.
    case duplicatedAudio(tokenIndex: Int)
    /// Token `index` starts before the token before it.
    case outOfOrder(tokenIndex: Int)
    /// Token `index` overlaps a declared gap: audio claimed both lost and transcribed.
    case tokenInsideGap(tokenIndex: Int)
    /// Gap `index` overlaps or precedes the gap before it.
    case gapsNotDisjoint(gapIndex: Int)
    /// Token `index` has an empty range, or lies outside `[0, audioEnd)`.
    case tokenOutOfBounds(tokenIndex: Int)
    /// Gap `index` is empty, or lies outside `[0, audioEnd)`.
    case gapOutOfBounds(gapIndex: Int)
    /// The transcript does not settle all accepted audio.
    case unsettledAudio(watermark: FramePosition, audioEnd: FramePosition)
}

public enum TranscriptAuditor {
    public static func audit(_ snapshot: SessionSnapshot) -> [TranscriptViolation] {
        audit(tokens: snapshot.finalized, gaps: snapshot.gaps, audioEnd: snapshot.audioEnd,
              settledThrough: snapshot.isFinished ? snapshot.watermark : nil)
    }

    /// - Parameter settledThrough: for a finished transcript, the frame it claims to have settled
    ///   up to (`nil` skips the settlement check).
    public static func audit(tokens: [TranscriptToken], gaps: [Range<FramePosition>], audioEnd: FramePosition, settledThrough: FramePosition?) -> [TranscriptViolation] {
        var violations = audit(tokens: tokens, gaps: gaps)
        let bounds: Range<FramePosition> = 0..<max(0, audioEnd)
        func inBounds(_ range: Range<FramePosition>) -> Bool {
            !range.isEmpty && range.lowerBound >= bounds.lowerBound && range.upperBound <= bounds.upperBound
        }
        for (index, token) in tokens.enumerated() where !inBounds(token.range) {
            violations.append(.tokenOutOfBounds(tokenIndex: index))
        }
        for (index, gap) in gaps.enumerated() where !inBounds(gap) {
            violations.append(.gapOutOfBounds(gapIndex: index))
        }
        if let settledThrough, settledThrough != audioEnd {
            violations.append(.unsettledAudio(watermark: settledThrough, audioEnd: audioEnd))
        }
        return violations
    }

    public static func audit(tokens: [TranscriptToken], gaps: [Range<FramePosition>]) -> [TranscriptViolation] {
        var violations: [TranscriptViolation] = []
        for index in tokens.indices.dropFirst() {
            let previous = tokens[index - 1].range
            let current = tokens[index].range
            if current.lowerBound < previous.lowerBound {
                violations.append(.outOfOrder(tokenIndex: index))
            } else if current.overlaps(previous) {
                violations.append(.duplicatedAudio(tokenIndex: index))
            }
        }
        for index in gaps.indices.dropFirst() where gaps[index].lowerBound < gaps[index - 1].upperBound {
            violations.append(.gapsNotDisjoint(gapIndex: index))
        }
        for (index, token) in tokens.enumerated() where gaps.contains(where: { $0.overlaps(token.range) }) {
            violations.append(.tokenInsideGap(tokenIndex: index))
        }
        return violations
    }
}
