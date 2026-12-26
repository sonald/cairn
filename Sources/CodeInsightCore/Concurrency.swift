import Foundation

/// Runs `work` away from the caller's actor; cancelling the caller cancels it.
public func detachedValue<Value: Sendable>(
    priority: TaskPriority? = .userInitiated, _ work: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let task = Task.detached(priority: priority, operation: work)
    return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
}

/// A value that arrives once, from any thread; the first one counts.
public final class Promise<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var known: Value?
    private var waiting: CheckedContinuation<Value, Never>?

    public init() {}

    public func resolve(_ value: Value) {
        lock.withLock { () -> CheckedContinuation<Value, Never>? in
            guard known == nil else { return nil }
            known = value
            defer { waiting = nil }
            return waiting
        }?.resume(returning: value)
    }

    /// Waits for the value, for one caller; cancelling the wait resolves it
    /// to `cancelled`, where that is given. Stays on the caller's actor:
    /// nothing that actor does next comes before the wait.
    public func value(cancelled: Value? = nil, isolation: isolated (any Actor)? = #isolation) async -> Value {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let value = lock.withLock {
                    if known == nil { waiting = continuation }
                    return known
                }
                if let value { continuation.resume(returning: value) }
            }
        } onCancel: {
            if let cancelled { resolve(cancelled) }
        }
    }
}
