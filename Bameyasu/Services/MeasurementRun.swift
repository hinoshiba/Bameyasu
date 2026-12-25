import os

/// Each run owns its own window. The sensor callbacks keep that same window
/// even when a later measurement has started. Only numeric summaries cross
/// to the scan view, which reads them on the existing countdown ticks.
struct MeasurementRun<Window: Sendable>: Sendable {
    private let window: OSAllocatedUnfairLock<Window>
    private let running = OSAllocatedUnfairLock(initialState: false)

    init(_ window: Window) {
        self.window = OSAllocatedUnfairLock(initialState: window)
    }

    var snapshot: Window { window.withLock { $0 } }
    var isRunning: Bool { running.withLock { $0 } }

    /// A reader can hold the summary lock. Keep accepting samples during
    /// that read without waiting for it or carrying pre-start audio into
    /// the first active window.
    var acceptsAudio: Bool { running.withLockIfAvailable { $0 } == true }

    func start() {
        setRunning(true)
    }

    func record(_ sample: @Sendable (inout Window) -> Void) {
        window.withLock { value in
            guard isRunning else { return }
            sample(&value)
        }
    }

    /// Recheck at publication: a stop can overlap the analysis.
    func publishIfAvailable(_ sample: Window) {
        _ = window.withLockIfAvailable { value in
            if acceptsAudio { value = sample }
        }
    }

    func stop() {
        setRunning(false)
    }

    private func setRunning(_ value: Bool) {
        // Serialize transitions with publication. When both locks are
        // needed the window always comes first.
        window.withLock { _ in running.withLock { $0 = value } }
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
