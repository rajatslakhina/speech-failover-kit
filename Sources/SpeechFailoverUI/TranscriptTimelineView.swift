import SwiftUI
import SpeechFailover

/// Draws a session as a strip of audio: finalized words coloured by the engine that finalized
/// them, declared gaps in red, the volatile hypothesis outlined, and a tick where each replacement
/// engine started re-hearing audio.
public struct TranscriptTimelineView: View {
    private let snapshot: SessionSnapshot
    private let colors: EngineColors

    public init(snapshot: SessionSnapshot, colors: EngineColors) {
        self.snapshot = snapshot
        self.colors = colors
    }

    public var body: some View {
        Canvas { context, size in
            // `max(1, …)` keeps the scale finite for an empty session.
            let total = Double(max(1, snapshot.audioEnd))
            func x(_ frame: FramePosition) -> CGFloat { CGFloat(Double(frame) / total) * size.width }
            func rect(_ range: Range<FramePosition>, inset: CGFloat) -> CGRect {
                CGRect(x: x(range.lowerBound), y: inset, width: max(1, x(range.upperBound) - x(range.lowerBound)), height: size.height - inset * 2)
            }
            context.fill(Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 6), with: .color(.secondary.opacity(0.12)))
            for gap in snapshot.gaps {
                context.fill(Path(rect(gap, inset: 0)), with: .color(.red.opacity(0.35)))
            }
            for token in snapshot.finalized {
                context.fill(Path(roundedRect: rect(token.range, inset: 6), cornerRadius: 2), with: .color(colors.color(for: token.engine)))
            }
            for token in snapshot.volatile {
                context.stroke(Path(roundedRect: rect(token.range, inset: 6), cornerRadius: 2), with: .color(.secondary), lineWidth: 1)
            }
            for record in snapshot.failovers {
                guard case .replacedBy(let engine, let replayFrom, _) = record.outcome else { continue }
                var tick = Path()
                tick.move(to: CGPoint(x: x(replayFrom), y: 0))
                tick.addLine(to: CGPoint(x: x(replayFrom), y: size.height))
                context.stroke(tick, with: .color(colors.color(for: engine)), style: StrokeStyle(lineWidth: 2, dash: [3, 2]))
            }
            var watermark = Path()
            watermark.move(to: CGPoint(x: x(snapshot.watermark), y: 0))
            watermark.addLine(to: CGPoint(x: x(snapshot.watermark), y: size.height))
            context.stroke(watermark, with: .color(.primary), lineWidth: 1)
        }
        .frame(height: 44)
        .accessibilityElement()
        .accessibilityLabel("Audio timeline: \(snapshot.finalized.count) words, \(snapshot.gaps.count) lost spans, \(snapshot.engineSwitches) engine switches")
    }
}

/// A stable colour per engine, assigned in the order engines are listed.
public struct EngineColors: Sendable {
    private let assigned: [EngineID: Int]
    private static let palette: [Color] = [.blue, .green, .orange, .purple, .teal, .pink]

    public init(engines: [EngineID]) {
        var assigned: [EngineID: Int] = [:]
        for (index, engine) in engines.enumerated() where assigned[engine] == nil {
            assigned[engine] = index
        }
        self.assigned = assigned
    }

    public func color(for engine: EngineID) -> Color {
        guard let index = assigned[engine] else { return .gray }
        return Self.palette[index % Self.palette.count]
    }
}

/// The transcript as text: words coloured by engine, lost spans inline in red, the volatile
/// hypothesis in grey.
public struct TranscriptTextView: View {
    private let snapshot: SessionSnapshot
    private let colors: EngineColors
    private let framesPerSecond: Int64

    public init(snapshot: SessionSnapshot, colors: EngineColors, framesPerSecond: Int64) {
        self.snapshot = snapshot
        self.colors = colors
        self.framesPerSecond = max(1, framesPerSecond)
    }

    private enum Piece {
        case word(TranscriptToken)
        case gap(Range<FramePosition>)
    }

    public var body: some View {
        let pieces = (snapshot.finalized.map { (start: $0.range.lowerBound, piece: Piece.word($0)) }
            + snapshot.gaps.map { (start: $0.lowerBound, piece: Piece.gap($0)) })
            .sorted { $0.start < $1.start }
        var text = AttributedString()
        func append(_ string: String, color: Color, font: Font) {
            var run = AttributedString(string)
            run.foregroundColor = color
            run.font = font
            text.append(run)
        }
        for (_, piece) in pieces {
            switch piece {
            case .word(let token):
                append(token.text + " ", color: colors.color(for: token.engine), font: .body)
            case .gap(let gap):
                let seconds = Double(gap.upperBound - gap.lowerBound) / Double(framesPerSecond)
                append("⟨lost \(seconds.formatted(.number.precision(.fractionLength(2)))) s⟩ ", color: .red, font: .body.bold())
            }
        }
        for token in snapshot.volatile {
            append(token.text + " ", color: .secondary, font: .body.italic())
        }
        return Text(text)
            .font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
