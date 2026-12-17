/// The port every speech engine implements: Apple's `SpeechAnalyzer`, an open model running
/// through llama.cpp or Core ML, or a server. Adapters for real engines are not part of this
/// package; `ScriptedEngine` is a deterministic implementation for tests and demos.
public protocol TranscriptionEngine: Sendable {
    var id: EngineID { get }
    var capabilities: EngineCapabilities { get }
    /// Starts a fresh recognition stream. A stream hears only the audio fed to it.
    func makeStream(locale: String) async throws -> any RecognitionStream
}

/// One recognition pass. The session never has two calls in flight on a live stream and never
/// calls `feed` after `finish`. A call that misses its deadline is cancelled and abandoned: it may
/// keep running, `cancel()` may be called while that `feed` or `finish` is still in flight, and
/// the engine may be asked for a new stream while the abandoned one is still stuck. Adapters must
/// tolerate all three.
public protocol RecognitionStream: Sendable {
    func feed(_ chunk: AudioChunk) async throws -> [RecognitionEvent]
    func finish() async throws -> [RecognitionEvent]
    /// Called when the session abandons this stream (failover, timeout, `cancel()`, or a stream
    /// that finished starting after its deadline), possibly while a `feed` or `finish` is still
    /// in flight. Release the model and other resources here. The session
    /// does not wait for it.
    func cancel() async
}

extension RecognitionStream {
    public func cancel() async {}
}

/// What the router needs to know about an engine before choosing it.
public struct EngineCapabilities: Sendable, Equatable {
    /// BCP-47 identifiers, e.g. "en-US".
    public var locales: Set<String>
    /// Memory the engine needs resident while it runs (model weights plus working set).
    public var residentMemoryMB: Int
    /// The engine needs a downloaded asset (a model file) before it can start.
    public var requiresInstalledAsset: Bool
    /// The engine is heavy enough that it should not start under thermal pressure.
    public var isThermallyHeavy: Bool

    public init(locales: Set<String>, residentMemoryMB: Int, requiresInstalledAsset: Bool, isThermallyHeavy: Bool) {
        self.locales = locales
        self.residentMemoryMB = residentMemoryMB
        self.requiresInstalledAsset = requiresInstalledAsset
        self.isThermallyHeavy = isThermallyHeavy
    }
}

/// Mirrors `ProcessInfo.ThermalState` without importing Foundation.
public enum ThermalLevel: Int, Sendable, Comparable, CaseIterable {
    case nominal, fair, serious, critical
    public static func < (lhs: ThermalLevel, rhs: ThermalLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// A reading of the device, taken each time the session has to choose an engine.
public struct DeviceConditions: Sendable, Equatable {
    public var availableMemoryMB: Int
    public var thermal: ThermalLevel
    public var installedAssets: Set<EngineID>

    public init(availableMemoryMB: Int, thermal: ThermalLevel, installedAssets: Set<EngineID>) {
        self.availableMemoryMB = availableMemoryMB
        self.thermal = thermal
        self.installedAssets = installedAssets
    }
}

public enum RejectionReason: Sendable, Equatable, Hashable {
    case unsupportedLocale
    case assetNotInstalled
    case insufficientMemory(requiredMB: Int, availableMB: Int)
    case thermalPressure(ThermalLevel)
    /// The engine has used up its failure allowance in this session.
    case failedTooOften
}

public struct Rejection: Sendable, Equatable, Hashable {
    public let engine: EngineID
    public let reason: RejectionReason
}

/// Which engines may run now, best first, and why the others may not.
public struct RoutingDecision: Sendable, Equatable {
    public let eligible: [EngineID]
    public let rejected: [Rejection]
}

/// Chooses engines. Pure and synchronous, so every routing rule is a plain unit test.
///
/// Priority is the order the caller listed the engines in: the router never reorders, it only
/// filters. Product intent (prefer the private on-device model, fall back to the system engine)
/// belongs to the app; the router enforces only what the device can actually run right now.
public struct EngineRouter: Sendable {
    /// Thermally heavy engines are rejected when the device is hotter than this.
    public let heavyEngineThermalCeiling: ThermalLevel

    public init(heavyEngineThermalCeiling: ThermalLevel = .fair) {
        self.heavyEngineThermalCeiling = heavyEngineThermalCeiling
    }

    public func route(
        _ engines: [any TranscriptionEngine],
        locale: String,
        conditions: DeviceConditions,
        exhausted: Set<EngineID>
    ) -> RoutingDecision {
        var eligible: [EngineID] = []
        var rejected: [Rejection] = []
        for engine in engines {
            let caps = engine.capabilities
            let reason: RejectionReason?
            if exhausted.contains(engine.id) {
                reason = .failedTooOften
            } else if !caps.locales.contains(locale) {
                reason = .unsupportedLocale
            } else if caps.requiresInstalledAsset && !conditions.installedAssets.contains(engine.id) {
                reason = .assetNotInstalled
            } else if caps.residentMemoryMB > conditions.availableMemoryMB {
                reason = .insufficientMemory(requiredMB: caps.residentMemoryMB, availableMB: conditions.availableMemoryMB)
            } else if caps.isThermallyHeavy && conditions.thermal > heavyEngineThermalCeiling {
                reason = .thermalPressure(conditions.thermal)
            } else {
                reason = nil
            }
            if let reason {
                rejected.append(Rejection(engine: engine.id, reason: reason))
            } else {
                eligible.append(engine.id)
            }
        }
        return RoutingDecision(eligible: eligible, rejected: rejected)
    }
}
