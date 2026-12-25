import os

/// Each run owns its own window. The sensor callbacks keep that same window
/// even when a later measurement has started. Only numeric summaries cross
/// to the scan view, which reads them on the existing countdown ticks.
struct MeasurementRun<Window: Sendable>: Sendable {
    private struct State: Sendable {
        var window: Window
        var running = false
    }

    private let state: OSAllocatedUnfairLock<State>

    init(_ window: Window) {
        state = OSAllocatedUnfairLock(initialState: State(window: window))
    }

    var snapshot: Window { state.withLock { $0.window } }
    var isRunning: Bool { state.withLock { $0.running } }

    func start() {
        state.withLock { $0.running = true }
    }

    func record(_ sample: @Sendable (inout Window) -> Void) {
        state.withLock { state in
            guard state.running else { return }
            sample(&state.window)
        }
    }

    /// Nonblocking handoff for audio. Never wait for a snapshot reader.
    func publishIfAvailable(_ window: Window) {
        _ = state.withLockIfAvailable { state in
            if state.running { state.window = window }
        }
    }

    func stop() {
        state.withLock { $0.running = false }
    }
}

/// Only one request may own a pending start. A cancellation lets the user
/// retry immediately, even if an old permission prompt has not returned yet.
struct SensorStartGate {
    private(set) var generation: UInt64 = 0
    private var starting = false

    mutating func begin() throws -> UInt64 {
        try Task.checkCancellation()
        guard !starting else { throw CancellationError() }
        starting = true
        generation &+= 1
        return generation
    }

    mutating func finish(_ owner: UInt64) {
        if generation == owner { starting = false }
    }

    mutating func cancel() {
        generation &+= 1
        starting = false
    }
}
