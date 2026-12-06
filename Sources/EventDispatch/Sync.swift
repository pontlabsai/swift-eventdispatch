import Foundation

/// A short, non-suspending critical section. Never `await` inside
/// `locked`: waiting is done with suspension ([Deferred], [Condition])
/// outside it.
final class SyncLock: @unchecked Sendable {
    private let lock = NSLock()

    @inline(__always)
    func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// A one-shot value: `complete` once, any number of tasks `wait` for it.
/// A waiting task that is cancelled stops waiting (throws
/// `CancellationError`); the value is not affected.
public final class Deferred<T: Sendable>: @unchecked Sendable {
    private let lock = SyncLock()
    private var value: T?
    private var waiters: [UInt64: CheckedContinuation<T, Error>] = [:]
    private var nextToken: UInt64 = 0

    public init() {}

    /// Sets the value and wakes every waiter. Later calls do nothing; returns whether this one set it.
    @discardableResult
    public func complete(_ v: T) -> Bool {
        let w: [CheckedContinuation<T, Error>]? = lock.locked {
            if value != nil { return nil }
            value = v
            defer { waiters = [:] }
            return Array(waiters.values)
        }
        guard let w else { return false }
        for c in w { c.resume(returning: v) }
        return true
    }

    public var isCompleted: Bool { lock.locked { value != nil } }

    /// The value, if set.
    public var peek: T? { lock.locked { value } }

    /// Suspends until the value is set.
    public func wait() async throws -> T {
        if let v = peek { return v }
        let token: UInt64 = lock.locked { nextToken += 1; return nextToken }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
                let ready: T? = lock.locked {
                    if let v = value { return v }
                    waiters[token] = c
                    return nil
                }
                if let ready { return c.resume(returning: ready) }
                // Cancelled before we registered: onCancel found nothing to resume, so do it here.
                if Task.isCancelled, let mine = lock.locked({ waiters.removeValue(forKey: token) }) {
                    mine.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            let c = lock.locked { waiters.removeValue(forKey: token) }
            c?.resume(throwing: CancellationError())
        }
    }
}

/// A condition variable for tasks (the reference's `<name>_cv`):
/// `notifyAll` wakes every waiter, from any thread. Read `generation`
/// before checking the condition, then `wait(seen:)` on it, so a notify
/// in between is never lost.
public final class Condition: @unchecked Sendable {
    private let lock = SyncLock()
    private var gen: UInt64 = 0
    private var current = Deferred<Void>()

    public init() {}

    public var generation: UInt64 { lock.locked { gen } }

    /// Suspends until a notify after `seen` (now, if nil).
    public func wait(seen: UInt64? = nil) async {
        let d: Deferred<Void>? = lock.locked {
            if let seen, seen != gen { return nil }
            return current
        }
        guard let d else { return }
        _ = try? await d.wait()
    }

    /// As `wait`, giving up after `seconds`; false on timeout.
    public func wait(seen: UInt64? = nil, timeout seconds: Double) async -> Bool {
        let s = seen ?? generation
        return await withTimeout(seconds) { await self.wait(seen: s) } != nil
    }

    public func notifyAll() {
        let d: Deferred<Void> = lock.locked {
            gen &+= 1
            defer { current = Deferred<Void>() }
            return current
        }
        d.complete(())
    }
}

/// Runs `body`, giving up after `seconds`: nil on timeout (the body is cancelled).
public func withTimeout<T: Sendable>(_ seconds: Double, _ body: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { g in
        g.addTask { await body() }
        g.addTask {
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1e9))
            return nil
        }
        let first = await g.next() ?? nil
        g.cancelAll()
        return first
    }
}
