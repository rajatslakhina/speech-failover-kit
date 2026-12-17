/// One dictation session that survives its speech engine failing.
///
/// Audio goes into a bounded replay buffer, then to the current engine. When the engine throws, or
/// a call runs past its deadline, the session asks the router for the next engine, rewinds to the
/// transcript watermark (minus a short pre-roll for acoustic context) and replays the buffered
/// audio the failed engine never finalized. Words the new engine re-recognises behind the
/// watermark are dropped by the ledger, so no audio is written into the transcript twice; audio that already left
/// the buffer is declared lost rather than skipped. When `finish()` returns, every frame of
/// accepted audio is settled, either by an engine's finalization promise or by a declared gap.
///
/// Concurrency: the session has at most one call in flight on its live stream (`drain`, or
/// `finish` once the drain has stopped). A call that misses its deadline is abandoned and may
/// still be running in the background while the replacement is called. Every stream gets an `epoch`; after each `await` on an engine call the session
/// checks the epoch is unchanged before using the result, so a result from a stream that was
/// replaced or cancelled while the call was in flight is discarded, never applied.
/// `ingest` waits for the engine to catch up, which gives a producer that awaits it natural
/// backpressure; a producer that does not await can outrun the engine, and audio evicted before
/// any engine heard it is declared lost and counted in `overruns`.
public actor TranscriptionSession {
    private let engines: [any TranscriptionEngine]
    private let locale: String
    private let policy: FailoverPolicy
    private let router: EngineRouter
    private let conditions: @Sendable () -> DeviceConditions
    private let sleep: @Sendable (Duration) async throws -> Void

    private var buffer: AudioRingBuffer
    private var ledger: TranscriptLedger
    private var state: SessionState = .idle
    private var stream: (any RecognitionStream)?
    /// Incremented whenever `stream` changes. Results are applied only if it is unchanged.
    private var epoch = 0
    /// End of the audio fed to the current stream. Rewound on failover.
    private var heardThrough: FramePosition = 0
    /// End of the audio any stream has heard; never rewound. Audio evicted past it was never
    /// heard by any engine, which is what `overruns` counts.
    private var heardByAnyEngine: FramePosition = 0
    /// The failure whose replacement is being started. If `cancel()` arrives meanwhile, it is
    /// recorded as stopped by cancellation, so every failure keeps exactly one record.
    private var unresolvedFailure: (engine: EngineID, cause: FailureCause)?
    private var records: [FailoverRecord] = []
    private var failoversUsed = 0
    private var failureCounts: [EngineID: Int] = [:]
    private var exhausted: Set<EngineID> = []
    private var lastRouting: RoutingDecision?
    private var clampedFinalizations = 0
    private var overruns = 0
    private var started = false
    private var closed = false
    private var finished = false
    // Stored tasks reference `self` only while they run: each clears itself or finishes.
    private var pumpTask: Task<Void, Never>?
    private var finishTask: Task<SessionSnapshot, Never>?
    // `finish()` and `ingest` wait for this, so a `finish()` that arrives while the first engine is
    // still starting cannot settle the transcript and then have the engine write into it.
    private var startTask: Task<Void, Never>?

    /// - Parameters:
    ///   - engines: candidates in priority order. IDs must be unique.
    ///   - conditions: read each time an engine is chosen, so routing sees the device as it is
    ///     at that moment (memory freed, phone cooled down).
    ///   - sleep: the timer behind the deadlines; `nil` means `Task.sleep(for:)`. Injectable so
    ///     tests decide when it fires. It should throw when its task is cancelled; one that does
    ///     not only keeps a finished timer task alive until it returns.
    public init(
        engines: [any TranscriptionEngine],
        locale: String,
        policy: FailoverPolicy = FailoverPolicy(),
        router: EngineRouter = EngineRouter(),
        conditions: @escaping @Sendable () -> DeviceConditions,
        sleep: (@Sendable (Duration) async throws -> Void)? = nil
    ) throws {
        try policy.validate()
        var seen: Set<EngineID> = []
        for engine in engines where !seen.insert(engine.id).inserted {
            throw SpeechFailoverError.duplicateEngineID(engine.id)
        }
        self.engines = engines
        self.locale = locale
        self.policy = policy
        self.router = router
        self.conditions = conditions
        // The real timer is built here rather than as a closure literal in the default argument:
        // with the Swift 6.3.3 toolchain (Xcode 26.6), calling that default-argument closure from
        // the deadline's timer task aborted with "freed pointer was not the last allocation".
        self.sleep = sleep ?? Self.realTimer
        self.buffer = try AudioRingBuffer(capacityFrames: policy.replayBufferFrames)
        self.ledger = TranscriptLedger(seamToleranceFrames: policy.seamToleranceFrames)
    }

    private static func realTimer(_ duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }

    // MARK: Public API

    /// Chooses the first engine and starts feeding any audio already ingested. Calling it again,
    /// or after `finish()` or `cancel()`, does nothing.
    public func start() async {
        guard !started, !closed else { return }
        started = true
        let task = Task {
            await self.activate(after: nil)
            await self.pump()
        }
        startTask = task
        await task.value
    }

    /// Accepts the next chunk of audio. Once `start()` has been called it returns when the engine
    /// has caught up with the chunk; before that the chunk is only buffered. Throws only for invalid
    /// audio or a closed session; engine failures are handled by failover.
    public func ingest(_ chunk: AudioChunk) async throws {
        guard !closed else { throw SpeechFailoverError.sessionClosed }
        try buffer.append(chunk)
        if case .failed = state {
            ledger.declareGap(upTo: buffer.end)
            return
        }
        guard started else { return }
        await startTask?.value
        await pump()
    }

    /// Lets the engine finalize what it heard, declares anything left unsettled as lost, and
    /// returns the final snapshot. Safe to call more than once; later calls return the same result.
    public func finish() async -> SessionSnapshot {
        if let finishTask { return await finishTask.value }
        closed = true
        let task = Task { await self.runFinish() }
        finishTask = task
        return await task.value
    }

    /// Stops recognition now: nothing more is recognised and everything not yet finalized is
    /// declared lost. An engine call in flight is cancelled and abandoned (its result, if it ever
    /// arrives, is discarded) and the stream's `cancel()` is called, so this returns promptly even
    /// if the engine ignores cancellation.
    public func cancel() async -> SessionSnapshot {
        if !isTerminal {
            closed = true
            stopRecognition(.cancelled, failure: unresolvedFailure)
            unresolvedFailure = nil
            startTask?.cancel()
            pumpTask?.cancel()
            finishTask?.cancel() // a finish() already waiting on the engine is interrupted too
        }
        return await finish()
    }

    public var snapshot: SessionSnapshot { makeSnapshot() }

    /// `finish()` or `cancel()` has been called (tests use it to wait for a racing finish).
    var isClosed: Bool { closed }

    // MARK: Feeding

    private var isTerminal: Bool {
        switch state {
        case .finished, .failed: true
        case .idle, .running, .switching: false
        }
    }

    private func pump() async {
        if pumpTask == nil {
            pumpTask = Task { await self.drain() }
        }
        await pumpTask?.value
    }

    private func drain() async {
        while case .running(let id) = state, let stream {
            guard let next = buffer.firstChunk(endingAfter: heardThrough) else { break }
            let gapEnd = next.start
            if gapEnd > heardThrough, heardThrough < buffer.evictedThrough, ledger.watermark < gapEnd {
                // Audio between here and `next` was evicted before this engine heard it. The
                // declaration starts at the watermark, not at `heardThrough`: the ledger keeps one
                // watermark and no gaps ahead of it, so audio this engine heard but had not
                // finalized is declared lost too (its words, if finalized later, are counted in
                // `droppedInsideGaps`). It is an overrun only if audio no engine ever heard was
                // evicted: replay audio a failed engine had heard, evicted before its replacement
                // re-heard it, is a loss at failover, and a stretch the source skipped was never
                // in the buffer at all (`gapEnd` can lie past one), so compare with what was evicted.
                if heardByAnyEngine < buffer.evictedThrough { overruns = Saturating.increment(overruns) }
                ledger.declareGap(upTo: gapEnd)
            }
            let myEpoch = epoch
            do {
                let events = try await withDeadline(policy.callTimeout) { try await stream.feed(next) }
                // Defensive: an abandoned call's answer is normally discarded by the deadline race;
                // this catches one that settles in the instant between an epoch change and the
                // cancellation reaching the race.
                guard epoch == myEpoch else { continue }
                heardThrough = max(heardThrough, next.end)
                heardByAnyEngine = max(heardByAnyEngine, heardThrough)
                apply(events, from: id)
            } catch {
                guard epoch == myEpoch else { continue }
                await failOver(from: id, cause: FailureCause(call: .feed, error: error, during: next.start..<next.end))
            }
        }
        pumpTask = nil
    }

    private func runFinish() async -> SessionSnapshot {
        await startTask?.value
        while let running = pumpTask { await running.value }
        if !started, !isTerminal { state = .failed(.notStarted) }
        while case .running = state {
            await pump() // re-feeds replayed audio if the previous iteration failed over
            guard case .running(let id) = state, let stream else { break }
            let myEpoch = epoch
            do {
                let events = try await withDeadline(policy.callTimeout) { try await stream.finish() }
                guard epoch == myEpoch else { continue }
                apply(events, from: id)
                replaceStream(with: nil, cancellingOld: false)
                state = .finished(id)
            } catch {
                guard epoch == myEpoch else { continue }
                await failOver(from: id, cause: FailureCause(call: .finish, error: error, during: nil))
            }
        }
        ledger.clearVolatile()
        ledger.declareGap(upTo: buffer.end) // whatever no engine finalized
        finished = true
        return makeSnapshot()
    }

    private func apply(_ events: [RecognitionEvent], from engine: EngineID) {
        for event in events where ledger.apply(event, from: engine, heardThrough: heardThrough) {
            clampedFinalizations = Saturating.increment(clampedFinalizations)
        }
    }

    /// Swaps the current stream and bumps the epoch. An abandoned stream is asked to cancel in its
    /// own task, so an engine that hangs in `cancel()` cannot hold up failover.
    private func replaceStream(with newStream: (any RecognitionStream)?, cancellingOld: Bool = true) {
        if cancellingOld, let old = stream {
            Task { await old.cancel() }
        }
        stream = newStream
        epoch &+= 1 // only ever compared for equality, so wrapping is harmless
    }

    // MARK: Failover

    private func failOver(from failed: EngineID, cause: FailureCause) async {
        replaceStream(with: nil)
        state = .switching(from: failed)
        ledger.clearVolatile()
        await activate(after: (failed, cause))
    }

    /// Starts the best eligible engine. Loops while engines fail to start, recording each failure
    /// once, until one starts or recognition has to stop.
    private func activate(after initialFailure: (engine: EngineID, cause: FailureCause)?) async {
        var failure = initialFailure
        while true {
            // cancel() may have run before this task did: start nothing and overwrite nothing.
            guard !isTerminal else { return }
            if let failure {
                let count = Saturating.increment(failureCounts[failure.engine, default: 0])
                failureCounts[failure.engine] = count
                if count >= policy.failuresPerEngine { exhausted.insert(failure.engine) }
                guard failoversUsed < policy.maxFailovers else {
                    stopRecognition(.failoverBudgetExhausted, failure: failure)
                    return
                }
                failoversUsed += 1
            }
            let decision = router.route(engines, locale: locale, conditions: conditions(), exhausted: exhausted)
            lastRouting = decision
            guard let chosen = decision.eligible.first,
                  let engine = engines.first(where: { $0.id == chosen }) else {
                stopRecognition(.noEligibleEngine, failure: failure)
                return
            }
            let locale = self.locale
            let myEpoch = epoch
            unresolvedFailure = failure
            defer { unresolvedFailure = nil }
            do {
                let newStream = try await withDeadline(policy.startTimeout, onLate: { await $0.cancel() }) {
                    try await engine.makeStream(locale: locale)
                }
                guard epoch == myEpoch, !isTerminal else {
                    Task { await newStream.cancel() } // the session was cancelled while it started
                    return
                }
                // Rewind. Audio the failed engine never finalized is replayed if still buffered;
                // the part already evicted is declared lost, never skipped silently.
                let oldest = buffer.oldestRetained
                var lost: Range<FramePosition>?
                if ledger.watermark < oldest {
                    lost = ledger.watermark..<oldest
                    ledger.declareGap(upTo: oldest)
                    // If audio no engine ever heard was evicted (before the first start, or while
                    // engines failed to start or were being replaced), that is an overrun. Compare
                    // with what was evicted, not `oldest`, which can lie past a source discontinuity.
                    if heardByAnyEngine < buffer.evictedThrough { overruns = Saturating.increment(overruns) }
                }
                // Both operands are >= 0, so the subtraction cannot overflow. Replay is whole
                // chunks, so the engine actually starts hearing at the start of the chunk that
                // contains `target`; record that, not the target.
                let target = max(oldest, ledger.watermark - policy.replayPrerollFrames)
                let replayStart = min(target, buffer.firstChunk(endingAfter: target)?.start ?? target)
                heardThrough = replayStart
                replaceStream(with: newStream)
                state = .running(chosen)
                if let failure {
                    records.append(FailoverRecord(
                        failed: failure.engine, cause: failure.cause, audioEnd: buffer.end,
                        outcome: .replacedBy(chosen, replayFrom: replayStart, lostToEviction: lost)))
                }
                return
            } catch {
                guard epoch == myEpoch, !isTerminal else { return }
                if let failure {
                    records.append(FailoverRecord(
                        failed: failure.engine, cause: failure.cause, audioEnd: buffer.end,
                        outcome: .replacementFailedToStart(chosen)))
                }
                failure = (chosen, FailureCause(call: .start, error: error, during: nil))
            }
        }
    }

    private func stopRecognition(_ reason: TerminalReason, failure: (engine: EngineID, cause: FailureCause)?) {
        replaceStream(with: nil)
        state = .failed(reason)
        ledger.clearVolatile()
        ledger.declareGap(upTo: buffer.end)
        if let failure {
            records.append(FailoverRecord(
                failed: failure.engine, cause: failure.cause, audioEnd: buffer.end,
                outcome: .recognitionStopped(reason)))
        }
    }

    /// Runs `operation`, or throws `SpeechFailoverError.timedOut` if `timeout` passes first.
    ///
    /// Whichever finishes first wins, and the session moves on at once. When the timer wins, the
    /// operation is cancelled **and abandoned**: an engine stuck in a native call that ignores
    /// cancellation keeps running in the background, but it no longer holds up the session, and
    /// anything it returns later is discarded. Cancelling the calling task (session `cancel()`)
    /// resolves the call immediately with `CancellationError` in the same way.
    /// `onLate` receives a value that arrives after the race was already decided (for a stream
    /// that finished starting too late, it cancels the stream so its model is released).
    private func withDeadline<T: Sendable>(
        _ timeout: Duration,
        onLate: (@Sendable (T) async -> Void)? = nil,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let sleep = self.sleep
        let race = DeadlineRace<T>()
        let work = Task {
            do {
                let value = try await operation()
                if !(await race.settle(.success(value))) { await onLate?(value) }
            } catch {
                await race.settle(.failure(error))
            }
        }
        let timer = Task {
            do {
                try await sleep(timeout)
            } catch {
                return // cancelled: the work finished first
            }
            if await race.settle(.failure(SpeechFailoverError.timedOut)) { work.cancel() }
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await race.value()
        } onCancel: {
            work.cancel()
            timer.cancel()
            Task { await race.settle(.failure(CancellationError())) }
        }
    }

    private func makeSnapshot() -> SessionSnapshot {
        SessionSnapshot(
            state: state,
            isFinished: finished,
            finalized: ledger.finalized,
            volatile: ledger.volatile,
            gaps: ledger.gaps,
            watermark: ledger.watermark,
            audioEnd: buffer.end,
            failovers: records,
            lastRouting: lastRouting,
            droppedDuplicates: ledger.droppedDuplicates,
            droppedStraddling: ledger.droppedStraddling,
            droppedInsideGaps: ledger.droppedInsideGaps,
            acceptedAcrossSeam: ledger.acceptedAcrossSeam,
            droppedMalformed: ledger.droppedMalformed,
            clampedFinalizations: clampedFinalizations,
            overruns: overruns,
            sourceDiscontinuities: buffer.discontinuities)
    }
}

/// A one-shot result shared by the work and the timer of one deadline: the first `settle` wins,
/// later ones are ignored, and `value()` returns the winner whether it arrives before or after.
private actor DeadlineRace<T: Sendable> {
    private var result: Result<T, any Error>?
    private var waiter: CheckedContinuation<T, any Error>?

    /// Returns `true` if this call decided the outcome.
    @discardableResult
    func settle(_ outcome: Result<T, any Error>) -> Bool {
        guard result == nil else { return false }
        result = outcome
        waiter?.resume(with: outcome)
        waiter = nil
        return true
    }

    func value() async throws -> T {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { waiter = $0 }
    }
}
