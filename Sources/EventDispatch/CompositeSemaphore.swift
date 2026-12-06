import Foundation

/// The round counter wraps here (spec cs.md#rounds).
let ROLLOVER = 100

/// Thrown by `CompositeSemaphore.acquire` when the right is already waiting.
public struct RightWaitingError: Error, CustomStringConvertible {
    public let id: String
    public var description: String { "right is already waiting: \(id)" }
}

/// Releases every waiting right once each of its lefts has been released
/// in the current round (spec cs.md#composite-semaphore).
///
/// The cut point: a right that acquires before a round completes is
/// released by it; one that acquires after waits for the next round.
/// Released rights are forgotten, so an identifier may acquire again.
public final class CompositeSemaphore: @unchecked Sendable, Hashable {
    private final class Right: @unchecked Sendable {
        let done = Deferred<Value>()
    }

    // left side
    private let leftLock = SyncLock()
    private var counters: [String: Int] = [:]
    private var tick = 1
    private var keyCount: Int
    private var inRound = false
    private var roundDone = Deferred<Void>()

    // right side
    private let rightLock = SyncLock()
    private var rights: [String: Right] = [:]

    public init<S: Sequence>(_ lefts: S) where S.Element == String {
        for l in lefts { counters[l] = 0 }
        keyCount = counters.count
    }

    public static func == (a: CompositeSemaphore, b: CompositeSemaphore) -> Bool { a === b }
    public func hash(into h: inout Hasher) { h.combine(ObjectIdentifier(self)) }

    /// Advances `k`'s counter to this round; false if already released this round.
    private func tickLeft(_ k: String) -> Bool {
        let v = counters[k]!
        if tick > v { counters[k] = v + 1; return true }
        if tick < v { counters[k] = 0; return true }  // the round counter wrapped
        return false
    }

    /// Releases left `k` for the current round. If that completes the round,
    /// every waiting right is released with `status` (1 if nil) and a new
    /// round begins. A key that is not a left does nothing.
    public func release(_ k: String, status: Value = nil) async {
        await Handoff.at("semaphore.release")
        releaseNow(k, status: status)
    }

    func releaseNow(_ k: String, status: Value) {
        let done: (rights: [Right], status: Value, round: Deferred<Void>)? = leftLock.locked {
            guard counters[k] != nil, tickLeft(k) else { return nil }
            inRound = true
            if keyCount > 0 { keyCount -= 1 }
            if keyCount > 0 { return nil }
            // take exactly the rights waiting now, O(1)
            let taken = rightLock.locked { () -> [String: Right] in
                defer { rights = [:] }
                return rights
            }
            tick = (tick + 1) % ROLLOVER
            keyCount = counters.count
            inRound = false
            let finished = roundDone
            roundDone = Deferred<Void>()
            return (Array(taken.values), status ?? 1, finished)
        }
        guard let done else { return }
        for r in done.rights { r.done.complete(done.status) }
        done.round.complete(())
    }

    /// Registers the right `id` and suspends until a round releases it,
    /// returning the round's status. `onRegistered`, if given, runs once the
    /// right is waiting: a round that completes after it releases this right.
    public func acquire(_ id: String, onRegistered: (@Sendable () async -> Void)? = nil) async throws -> Value {
        await Handoff.at("semaphore.acquire")
        let right: Right = try rightLock.locked {
            if rights[id] != nil { throw RightWaitingError(id: id) }
            let r = Right()
            rights[id] = r
            return r
        }
        do {
            await onRegistered?()
            return try await right.done.wait()
        } catch {
            rightLock.locked { if rights[id] === right { rights[id] = nil } }
            throw error
        }
    }

    /// Whether the right `id` is waiting.
    public func waiting(_ id: String) -> Bool { rightLock.locked { rights[id] != nil } }

    /// Releases every waiting right with `status`, without a round (clearing CS waits).
    public func releaseAll(_ status: Value) {
        let taken = rightLock.locked { () -> [String: Right] in
            defer { rights = [:] }
            return rights
        }
        for r in taken.values { r.done.complete(status) }
    }

    /// Adds a left; if a round is in progress, waits for it to end.
    public func addLeft(_ k: String) async {
        await betweenRounds {
            if counters[k] == nil {
                counters[k] = ((tick - 1) % ROLLOVER + ROLLOVER) % ROLLOVER
                keyCount += 1
            }
        }
    }

    /// Removes a left (a key that is not a left does nothing); waits for a round in progress.
    public func clearLeft(_ k: String) async {
        await betweenRounds {
            if counters.removeValue(forKey: k) != nil { keyCount -= 1 }
        }
    }

    private func betweenRounds(_ change: () -> Void) async {
        while true {
            let wait: Deferred<Void>? = leftLock.locked {
                if inRound { return roundDone }
                change()
                return nil
            }
            guard let wait else { return }
            _ = try? await wait.wait()
        }
    }
}
