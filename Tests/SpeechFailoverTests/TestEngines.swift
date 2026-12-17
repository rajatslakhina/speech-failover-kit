import XCTest
@testable import SpeechFailover

private let plainCapabilities = EngineCapabilities(locales: ["en-US"], residentMemoryMB: 100, requiresInstalledAsset: false, isThermallyHeavy: false)

/// Behaves like a `ScriptedEngine` until it is fed audio past `hangAfter`, then never returns
/// (until cancelled) and raises `signal` so the test's timer fires exactly then.
struct HangingEngine: TranscriptionEngine {
    let id: EngineID
    let capabilities = plainCapabilities
    let hangAfter: FramePosition
    let signal: Signal

    func makeStream(locale: String) async throws -> any RecognitionStream {
        HangingStream(inner: ScriptedStream(id: id, words: script(sentence), lag: 1500, faults: []), hangAfter: hangAfter, signal: signal)
    }
}

struct HangingStream: RecognitionStream {
    let inner: ScriptedStream
    let hangAfter: FramePosition
    let signal: Signal

    func feed(_ chunk: AudioChunk) async throws -> [RecognitionEvent] {
        if chunk.end > hangAfter {
            await signal.set()
            try await Task.sleep(for: .seconds(86_400))
            return []
        }
        return try await inner.feed(chunk)
    }

    func finish() async throws -> [RecognitionEvent] { try await inner.finish() }
}

/// Claims every feed finalizes all audio up to `FramePosition.max`.
struct OverclaimingEngine: TranscriptionEngine {
    let id: EngineID = "overclaiming"
    let capabilities = plainCapabilities

    func makeStream(locale: String) async throws -> any RecognitionStream { OverclaimingStream() }
}

struct OverclaimingStream: RecognitionStream {
    func feed(_ chunk: AudioChunk) async throws -> [RecognitionEvent] { [.finalized([], through: .max)] }
    func finish() async throws -> [RecognitionEvent] { [.finalized([], through: .max)] }
}

actor Gate {
    private(set) var isOpen = false
    private(set) var isWaiting = false
    func open() { isOpen = true }
    func markWaiting() { isWaiting = true }
    private(set) var hasReturned = false
    func markReturned() { hasReturned = true }
    func pass() async throws {
        guard !isOpen else { return }
        isWaiting = true
        while !isOpen { try await Task.sleep(for: .milliseconds(1)) }
    }
}

/// A scripted engine (lag 0) whose first `feed` blocks until the test opens the gate.
struct GatedEngine: TranscriptionEngine {
    let id: EngineID = "gated"
    let capabilities = plainCapabilities
    let gate: Gate

    func makeStream(locale: String) async throws -> any RecognitionStream {
        GatedStream(inner: ScriptedStream(id: id, words: script(sentence), lag: 0, faults: []), gate: gate)
    }
}

struct GatedStream: RecognitionStream {
    let inner: ScriptedStream
    let gate: Gate

    func feed(_ chunk: AudioChunk) async throws -> [RecognitionEvent] {
        try await gate.pass()
        return try await inner.feed(chunk)
    }

    func finish() async throws -> [RecognitionEvent] { try await inner.finish() }
}

/// Polls `condition` until it holds, failing the test after five seconds.
func waitUntil(_ condition: @Sendable () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
    for _ in 0..<5000 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(1))
    }
    XCTFail("condition never became true", file: file, line: line)
}

/// Counts calls the session makes, so tests can assert on side effects, not only on output.
actor Probe {
    private(set) var makeCalls = 0
    private(set) var finishCalls = 0
    private(set) var cancelCalls = 0
    func made() { makeCalls += 1 }
    func finished() { finishCalls += 1 }
    func cancelled() { cancelCalls += 1 }
}

/// A scripted engine (lag 1500) instrumented with a probe, an optional gate on `makeStream`, and an
/// optional hang in `makeStream` or `finish` that raises `signal` when it begins.
struct ProbeEngine: TranscriptionEngine {
    enum Hang: Sendable { case start, finish }
    let id: EngineID
    let capabilities = EngineCapabilities(locales: ["en-US"], residentMemoryMB: 100, requiresInstalledAsset: false, isThermallyHeavy: false)
    let probe: Probe
    var startGate: Gate?
    var hang: Hang?
    var signal: Signal?
    /// With `startGate`: wait for it while ignoring cancellation, and raise `signal` on entry.
    var startIgnoresCancellation = false

    func makeStream(locale: String) async throws -> any RecognitionStream {
        await probe.made()
        if let startGate {
            if startIgnoresCancellation {
                await startGate.markWaiting()
                await signal?.set()
                while await !startGate.isOpen { try? await Task.sleep(for: .milliseconds(1)) }
            } else {
                try await startGate.pass()
            }
        }
        if hang == .start {
            await signal?.set()
            try await Task.sleep(for: .seconds(86_400))
        }
        return ProbeStream(inner: ScriptedStream(id: id, words: script(sentence), lag: 1500, faults: []), probe: probe, hangOnFinish: hang == .finish, signal: signal)
    }
}

struct ProbeStream: RecognitionStream {
    let inner: ScriptedStream
    let probe: Probe
    let hangOnFinish: Bool
    let signal: Signal?

    func feed(_ chunk: AudioChunk) async throws -> [RecognitionEvent] { try await inner.feed(chunk) }

    func finish() async throws -> [RecognitionEvent] {
        await probe.finished()
        if hangOnFinish {
            await signal?.set()
            try await Task.sleep(for: .seconds(86_400))
        }
        return try await inner.finish()
    }

    func cancel() async { await probe.cancelled() }
}

/// First `feed` waits for the gate, then claims all audio up to `FramePosition.max` is final;
/// every later `feed` throws. Used to show the claim is clamped to what the engine heard, not to
/// what the session has buffered.
struct GatedOverclaimEngine: TranscriptionEngine {
    let id: EngineID = "overclaiming"
    let capabilities = EngineCapabilities(locales: ["en-US"], residentMemoryMB: 100, requiresInstalledAsset: false, isThermallyHeavy: false)
    let gate: Gate

    func makeStream(locale: String) async throws -> any RecognitionStream { GatedOverclaimStream(gate: gate, feeds: Counter()) }
}

actor Counter {
    private var value = 0
    func next() -> Int {
        value += 1
        return value
    }
}

struct GatedOverclaimStream: RecognitionStream {
    let gate: Gate
    let feeds: Counter

    func feed(_ chunk: AudioChunk) async throws -> [RecognitionEvent] {
        try await gate.pass()
        if await feeds.next() > 1 { throw ScriptedFault(message: "overclaiming crashed") }
        return [.finalized([], through: .max)]
    }

    func finish() async throws -> [RecognitionEvent] { [] }
}

/// First `feed` waits for the gate while ignoring task cancellation (it polls with `try?`), then
/// returns a finalized word anyway: the late answer of a call the session already abandoned.
struct LateAnswerEngine: TranscriptionEngine {
    var id: EngineID = "late"
    let capabilities = EngineCapabilities(locales: ["en-US"], residentMemoryMB: 100, requiresInstalledAsset: false, isThermallyHeavy: false)
    let gate: Gate
    var signal: Signal?

    func makeStream(locale: String) async throws -> any RecognitionStream { LateAnswerStream(gate: gate, signal: signal) }
}

struct LateAnswerStream: RecognitionStream {
    let gate: Gate
    let signal: Signal?

    func feed(_ chunk: AudioChunk) async throws -> [RecognitionEvent] {
        await gate.markWaiting()
        await signal?.set()
        while await !gate.isOpen { try? await Task.sleep(for: .milliseconds(1)) }
        await gate.markReturned()
        return [.finalized([RecognizedWord(range: chunk.start..<chunk.end, text: "late")], through: chunk.end)]
    }

    func finish() async throws -> [RecognitionEvent] { [] }
}

/// Records every deadline the session asks for, and never fires.
actor DeadlineRecorder {
    private(set) var requested: [Duration] = []
    func record(_ duration: Duration) { requested.append(duration) }
}

/// Device conditions a test can change between failovers.
final class ConditionsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DeviceConditions
    init(_ value: DeviceConditions) { self.value = value }
    var current: DeviceConditions {
        lock.lock(); defer { lock.unlock() }
        return value
    }
    func set(_ newValue: DeviceConditions) {
        lock.lock(); defer { lock.unlock() }
        value = newValue
    }
}
