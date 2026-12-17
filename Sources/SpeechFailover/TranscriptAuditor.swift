/// An independent check of a finished transcript. It does not trust the ledger: it re-derives the
/// invariants from the output alone, so it can be pointed at any transcript (this library's, a
/// naive concatenation, a server's) and it will say what is wrong with it.
public enum TranscriptViolation: Sendable, Equatable {
    /// Token `index` overlaps the token before it: the same audio was transcribed twice.
    case duplicatedAudio(tokenIndex: Int)
    /// Token `index` starts before the token before it.
    case outOfOrder(tokenIndex: Int)
    /// Token `index` overlaps a declared gap: audio claimed both lost and transcribed.
    case tokenInsideGap(tokenIndex: Int)
    /// Gap `index` overlaps or precedes the gap before it.
    case gapsNotDisjoint(gapIndex: Int)
    /// The transcript does not settle all accepted audio.
    case unsettledAudio(watermark: FramePosition, audioEnd: FramePosition)
}

public enum TranscriptAuditor {
    public static func audit(_ snapshot: SessionSnapshot) -> [TranscriptViolation] {
        var violations = audit(tokens: snapshot.finalized, gaps: snapshot.gaps)
        if snapshot.isFinished && snapshot.watermark != snapshot.audioEnd {
            violations.append(.unsettledAudio(watermark: snapshot.watermark, audioEnd: snapshot.audioEnd))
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
