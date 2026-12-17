import XCTest
@testable import SpeechFailover

/// Word `i` occupies frames [i*1500 + 250, i*1500 + 1250): 1000 frames of speech, 500 of silence.
func script(_ texts: [String]) -> [RecognizedWord] {
    texts.enumerated().map { index, text in
        let start = Int64(index) * 1500 + 250
        return RecognizedWord(range: start..<(start + 1000), text: text)
    }
}

let sentence = ["the", "replay", "buffer", "keeps", "audio", "the", "engine", "has", "not", "finalized", "yet", "so", "nothing", "is", "lost"]

func capabilities(locales: Set<String> = ["en-US"], memoryMB: Int = 100, asset: Bool = false, heavy: Bool = false) -> EngineCapabilities {
    EngineCapabilities(locales: locales, residentMemoryMB: memoryMB, requiresInstalledAsset: asset, isThermallyHeavy: heavy)
}

func engine(_ id: EngineID, lag: Int64 = 1500, faults: [ScriptedEngine.Fault] = [], words: [RecognizedWord] = script(sentence), caps: EngineCapabilities = capabilities()) -> ScriptedEngine {
    ScriptedEngine(id: id, capabilities: caps, words: words, finalizationLag: lag, faults: faults)
}

let roomyDevice = DeviceConditions(availableMemoryMB: 4096, thermal: .nominal, installedAssets: [])

/// A timer that never fires on its own; it is cancelled when the engine call finishes first.
let neverTimesOut: @Sendable (Duration) async throws -> Void = { _ in
    try await Task.sleep(for: .seconds(3_600))
}

/// Opened by a test engine when it starts hanging; a sleeper that waits for it fires the timeout
/// exactly when the hang begins, so timeout tests do not depend on wall-clock timing.
actor Signal {
    private(set) var isSet = false
    func set() { isSet = true }
    func wait() async throws {
        while !isSet { try await Task.sleep(for: .milliseconds(1)) }
        isSet = false // consumed: the next engine call gets a timer that waits for a new hang
    }
}

func makeSession(
    _ engines: [any TranscriptionEngine],
    policy: FailoverPolicy = FailoverPolicy(maxFailovers: 3, failuresPerEngine: 1, callTimeout: .seconds(60), replayBufferFrames: 100_000, replayPrerollFrames: 0),
    conditions: DeviceConditions = roomyDevice,
    locale: String = "en-US",
    sleep: @escaping @Sendable (Duration) async throws -> Void = neverTimesOut
) throws -> TranscriptionSession {
    try TranscriptionSession(engines: engines, locale: locale, policy: policy, conditions: { conditions }, sleep: sleep)
}

/// Feeds `[from, to)` in chunks of `chunk` frames.
func feed(_ session: TranscriptionSession, from: Int64 = 0, to: Int64, chunk: Int64 = 500) async throws {
    var position = from
    while position < to {
        let size = min(chunk, to - position)
        try await session.ingest(AudioChunk(start: position, frameCount: size))
        position += size
    }
}

/// End of the scripted sentence plus trailing silence.
let sentenceEnd: Int64 = Int64(sentence.count) * 1500

/// Fails the test (and returns false) unless `value` has exactly `count` elements.
func expectCount<C: Collection>(_ value: C, _ count: Int, file: StaticString = #filePath, line: UInt = #line) -> Bool {
    XCTAssertEqual(value.count, count, file: file, line: line)
    return value.count == count
}
