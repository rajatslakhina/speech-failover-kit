import SwiftUI
import Observation
import SpeechFailover

/// One reproducible run: which engines, how the device looks, which policy, how much audio.
/// The app defines scenarios; this module only runs and draws them.
public struct PlaygroundScenario: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let summary: String
    public let engines: @Sendable () -> [any TranscriptionEngine]
    public let conditions: DeviceConditions
    public let policy: FailoverPolicy
    public let locale: String
    public let audioFrames: Int64
    public let chunkFrames: Int64
    public let framesPerSecond: Int64
    /// Wall-clock pause between chunks, so the run is watchable.
    public let pacing: Duration

    public init(id: String, title: String, summary: String, engines: @escaping @Sendable () -> [any TranscriptionEngine], conditions: DeviceConditions, policy: FailoverPolicy, locale: String, audioFrames: Int64, chunkFrames: Int64, framesPerSecond: Int64, pacing: Duration) {
        self.id = id
        self.title = title
        self.summary = summary
        self.engines = engines
        self.conditions = conditions
        self.policy = policy
        self.locale = locale
        self.audioFrames = audioFrames
        self.chunkFrames = chunkFrames
        self.framesPerSecond = framesPerSecond
        self.pacing = pacing
    }
}

@MainActor
@Observable
final class PlaygroundModel {
    private(set) var snapshot: SessionSnapshot?
    private(set) var engineIDs: [EngineID] = []
    private(set) var errorMessage: String?
    private(set) var isRunning = false
    private var runTask: Task<Void, Never>?
    private var runID = 0

    func run(_ scenario: PlaygroundScenario) {
        runTask?.cancel()
        runID += 1
        let thisRun = runID
        snapshot = nil
        errorMessage = nil
        let engines = scenario.engines()
        engineIDs = engines.map(\.id)
        isRunning = true
        runTask = Task { [weak self] in
            let outcome = await Self.execute(scenario, engines: engines) { snapshot in
                await MainActor.run {
                    guard let self, self.runID == thisRun else { return }
                    self.snapshot = snapshot
                }
            }
            guard let self, self.runID == thisRun else { return }
            switch outcome {
            case .success(let final): self.snapshot = final
            case .failure(let error): self.errorMessage = String(describing: error)
            }
            self.isRunning = false
        }
    }

    /// Stops any run and clears its results, so a newly selected scenario never shows another
    /// scenario's numbers (or formats them with the wrong sample rate).
    func reset() {
        runTask?.cancel()
        runTask = nil
        runID += 1
        snapshot = nil
        engineIDs = []
        errorMessage = nil
        isRunning = false
    }

    /// Feeds the scenario's audio chunk by chunk, reporting a snapshot after each chunk.
    nonisolated private static func execute(
        _ scenario: PlaygroundScenario,
        engines: [any TranscriptionEngine],
        report: @escaping @Sendable (SessionSnapshot) async -> Void
    ) async -> Result<SessionSnapshot, any Error> {
        let conditions = scenario.conditions
        let session: TranscriptionSession
        do {
            session = try TranscriptionSession(engines: engines, locale: scenario.locale, policy: scenario.policy, conditions: { conditions })
        } catch {
            return .failure(error)
        }
        do {
            await session.start()
            let step = max(1, scenario.chunkFrames)
            var position: Int64 = 0
            while position < scenario.audioFrames {
                try Task.checkCancellation()
                let size = min(step, scenario.audioFrames - position)
                try await session.ingest(AudioChunk(start: position, frameCount: size))
                position += size
                await report(await session.snapshot)
                try await Task.sleep(for: scenario.pacing)
            }
            return .success(await session.finish())
        } catch {
            // A replaced or abandoned run must not leave its session (and its engine) running.
            _ = await session.cancel()
            return .failure(error)
        }
    }
}

/// Pick a scenario, run it, and watch the transcript, the timeline and the failover log update.
public struct FailoverPlaygroundView: View {
    private let scenarios: [PlaygroundScenario]
    @State private var selectedID: String
    @State private var model = PlaygroundModel()
    private let autoRun: Bool

    /// - Parameters:
    ///   - initialScenarioID: selected on appear; the first scenario if `nil` or unknown.
    ///   - autoRun: start the selected scenario as soon as the view appears.
    public init(scenarios: [PlaygroundScenario], initialScenarioID: String? = nil, autoRun: Bool = false) {
        self.scenarios = scenarios
        let initial = scenarios.first(where: { $0.id == initialScenarioID })?.id ?? scenarios.first?.id ?? ""
        _selectedID = State(initialValue: initial)
        self.autoRun = autoRun
    }

    private var selected: PlaygroundScenario? { scenarios.first { $0.id == selectedID } }

    public var body: some View {
        if let scenario = selected {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    controls(scenario)
                    if let error = model.errorMessage {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                    }
                    if let snapshot = model.snapshot {
                        results(snapshot, scenario: scenario)
                    } else {
                        Text(model.isRunning ? "Starting…" : "Press Run to stream the scripted sentence through the engines.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()
            }
            .task {
                if autoRun { model.run(scenario) }
            }
            .onChange(of: selectedID) { model.reset() }
        } else {
            Text("No scenarios.").foregroundStyle(.secondary).padding()
        }
    }

    private func controls(_ scenario: PlaygroundScenario) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Scenario", selection: $selectedID) {
                    ForEach(scenarios) { Text($0.title).tag($0.id) }
                }
                .pickerStyle(.menu)
                .disabled(model.isRunning)
                Spacer()
                Button(model.isRunning ? "Running…" : "Run") { model.run(scenario) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isRunning)
            }
            Text(scenario.summary).font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func results(_ snapshot: SessionSnapshot, scenario: PlaygroundScenario) -> some View {
        let colors = EngineColors(engines: model.engineIDs)
        StatusHeader(snapshot: snapshot, framesPerSecond: scenario.framesPerSecond, colors: colors)
        TranscriptTimelineView(snapshot: snapshot, colors: colors)
        Legend(engines: model.engineIDs, colors: colors)
        GroupBox("Transcript") {
            TranscriptTextView(snapshot: snapshot, colors: colors, framesPerSecond: scenario.framesPerSecond)
        }
        GroupBox("Failover log") {
            FailoverLog(snapshot: snapshot, framesPerSecond: scenario.framesPerSecond)
        }
    }
}

private struct StatusHeader: View {
    let snapshot: SessionSnapshot
    let framesPerSecond: Int64
    let colors: EngineColors

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(stateText).font(.headline)
                Spacer()
                if snapshot.isFinished { settlementBadge }
            }
            HStack(spacing: 0) {
                metric("\(snapshot.finalized.count)", snapshot.finalized.count == 1 ? "word" : "words")
                metric("\(snapshot.engineSwitches)", snapshot.engineSwitches == 1 ? "engine switch" : "engine switches")
                metric("\(reheardDropped)", reheardDropped == 1 ? "re-heard word dropped" : "re-heard words dropped")
                metric(seconds(snapshot.lostFrames), "s declared lost")
            }
            if snapshot.acceptedAcrossSeam > 0 {
                Label(snapshot.acceptedAcrossSeam == 1
                      ? "1 word started behind the watermark but overlapped the previous word by no more than the seam allowance, so it was kept with its start clamped"
                      : "\(snapshot.acceptedAcrossSeam) words started behind the watermark but overlapped the previous word by no more than the seam allowance, so they were kept with their starts clamped",
                      systemImage: "arrow.left.and.right")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if snapshot.droppedStraddling > 0 {
                Label(snapshot.droppedStraddling == 1
                      ? "1 word at the seam repeated a transcribed word and ran on past it; that extra audio is declared lost"
                      : "\(snapshot.droppedStraddling) words at the seam repeated a transcribed word and ran on past it; that extra audio is declared lost",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    /// Words a replacement recognised again: exact repeats, and repeats that ran on past the
    /// watermark (whose extra audio is declared lost).
    private var reheardDropped: Int {
        snapshot.droppedDuplicates > Int.max - snapshot.droppedStraddling ? .max : snapshot.droppedDuplicates + snapshot.droppedStraddling
    }

    /// Green when nothing was lost; amber when the books close only because loss was declared.
    @ViewBuilder
    private var settlementBadge: some View {
        if !snapshot.isFullyAccounted {
            Label("Unsettled audio", systemImage: "xmark.octagon.fill")
                .font(.caption.bold()).foregroundStyle(.red)
        } else if snapshot.lostFrames > 0 {
            Label("Accounted for, \(seconds(snapshot.lostFrames)) s declared lost", systemImage: "exclamationmark.circle.fill")
                .font(.caption.bold()).foregroundStyle(.orange)
        } else {
            Label("All audio transcribed", systemImage: "checkmark.seal.fill")
                .font(.caption.bold()).foregroundStyle(.green)
        }
    }

    private var stateText: String {
        switch snapshot.state {
        case .idle: "Idle"
        case .running(let engine): "Listening with \(engine)"
        case .switching(let engine): "\(engine) failed; switching engines"
        case .finished(let engine): "Finished on \(engine)"
        case .failed(.notStarted): "Not started"
        case .failed(.noEligibleEngine): "No engine can run"
        case .failed(.failoverBudgetExhausted): "Stopped: failover budget used up"
        case .failed(.cancelled): "Cancelled"
        }
    }

    private func seconds(_ frames: Int64) -> String {
        (Double(frames) / Double(max(1, framesPerSecond))).formatted(.number.precision(.fractionLength(2)))
    }

    private func metric(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading) {
            Text(value).font(.title3.monospacedDigit().bold())
            Text(label).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct Legend: View {
    let engines: [EngineID]
    let colors: EngineColors

    var body: some View {
        HStack(spacing: 12) {
            ForEach(engines, id: \.self) { engine in
                Label(engine.rawValue, systemImage: "circle.fill")
                    .foregroundStyle(colors.color(for: engine))
            }
            Label("lost", systemImage: "square.fill").foregroundStyle(.red.opacity(0.5))
        }
        .font(.caption)
        .labelStyle(.titleAndIcon)
    }
}

private struct FailoverLog: View {
    let snapshot: SessionSnapshot
    let framesPerSecond: Int64

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if snapshot.failovers.isEmpty {
                Text("No failures.").foregroundStyle(.secondary)
            }
            ForEach(Array(snapshot.failovers.enumerated()), id: \.offset) { _, record in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: headline(record))
                        .font(.subheadline.bold())
                    Text(outcome(record.outcome)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let routing = snapshot.lastRouting, !routing.rejected.isEmpty {
                Divider()
                Text("Router skipped").font(.subheadline.bold())
                ForEach(routing.rejected, id: \.self) { rejection in
                    Text(verbatim: "\(rejection.engine): \(reason(rejection.reason))").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func time(_ frame: FramePosition) -> String {
        (Double(frame) / Double(max(1, framesPerSecond))).formatted(.number.precision(.fractionLength(2))) + " s"
    }

    private func headline(_ record: FailoverRecord) -> String {
        let how = record.cause.timedOut ? "timed out" : "failed"
        switch record.cause.call {
        case .feed:
            if let during = record.cause.during {
                return "\(record.failed) \(how) hearing \(time(during.lowerBound))–\(time(during.upperBound))"
            }
            return "\(record.failed) \(how) while hearing audio"
        case .start: return "\(record.failed) \(how) while starting"
        case .finish: return "\(record.failed) \(how) while finishing"
        }
    }

    private func outcome(_ outcome: FailoverOutcome) -> String {
        switch outcome {
        case .replacedBy(let engine, let replayFrom, let lost):
            let base = "\(engine) took over, re-hearing audio from \(time(replayFrom))"
            guard let lost else { return base + "; no audio it needed had left the replay buffer." }
            return base + "; \(time(lost.upperBound - lost.lowerBound)) had already left the replay buffer and is declared lost."
        case .replacementFailedToStart(let engine):
            return "\(engine) was chosen next but failed to start."
        case .recognitionStopped(let reason):
            return "Recognition stopped: \(describe(reason)). The rest of the audio is declared lost."
        }
    }

    private func describe(_ reason: TerminalReason) -> String {
        switch reason {
        case .notStarted: "the session was never started"
        case .noEligibleEngine: "no engine is eligible to run"
        case .failoverBudgetExhausted: "the failover budget is used up"
        case .cancelled: "the session was cancelled"
        }
    }

    private func reason(_ reason: RejectionReason) -> String {
        switch reason {
        case .unsupportedLocale: "locale not supported"
        case .assetNotInstalled: "model not downloaded"
        case .insufficientMemory(let required, let available): "needs \(required) MB, \(available) MB free"
        case .thermalPressure(let level): "device too hot (\(level))"
        case .failedTooOften: "failed too often this session"
        }
    }
}
