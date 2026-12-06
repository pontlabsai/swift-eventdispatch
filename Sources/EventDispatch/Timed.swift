import Foundation

/// TimerWait's status when its time ran out: the pending item is enqueued (spec timed.md).
public let TIMERWAIT_TIMEOUT = -1
/// TimerWait's status when an actor bailed: its finish does nothing.
public let TIMERWAIT_BAILED = 1

/// What a TimerWait keeps on the blackboard under `<key>_timer`: its status
/// (timeout by default) and the timer. `bail()` sets the status to bailed
/// and wakes the TimerWait early; its finish then enqueues nothing.
public final class TimerState: @unchecked Sendable {
    private let lock = SyncLock()
    private var _status = TIMERWAIT_TIMEOUT
    let timer = Deferred<Void>()

    public init() {}

    public var status: Int {
        get { lock.locked { _status } }
        set { lock.locked { _status = newValue } }
    }

    /// Cancels the TimerWait: its finish does nothing.
    public func bail() {
        status = TIMERWAIT_BAILED
        timer.complete(())
    }
}

/// Waits `seconds` of wall time on its own task, then enqueues its pending
/// item, unless an actor bailed (spec timed.md#timerwait). Item:
/// `["TimerWait", seconds, key, <pending item...>]`. While it waits,
/// `blackboard["<key>_timer"]` is its `TimerState`.
open class TimerWait: CommonEvent, @unchecked Sendable {
    private let lock = SyncLock()
    private var key = ""

    /// The item to enqueue on timeout: by default the rest of the arguments (flattened).
    open func pending(_ args: [Value]) -> Item { Array(args.dropFirst(2)) }

    open override func dispatch(_ ed: EventDispatch, _ args: [Value]) async throws -> Value {
        guard args.count >= 2, let seconds = asDouble(args[0]), seconds >= 0 else {
            throw EventDispatchError("TimerWait: want seconds >= 0, key, pending item")
        }
        let k = "\(args[1].map { "\($0)" } ?? "nil")_timer"
        lock.locked { key = k }
        let state = TimerState()
        blackboard?[k] = state
        // the timer: whichever comes first, the time or a bail
        _ = await withTimeout(seconds) { _ = try? await state.timer.wait() }
        return nil
    }

    open override func finish(_ ed: EventDispatch, _ args: [Value]) async throws {
        let k = lock.locked { key }
        let state = blackboard?[k] as? TimerState
        blackboard?.remove(k)
        if state?.status ?? TIMERWAIT_TIMEOUT == TIMERWAIT_TIMEOUT {
            (ed as! BlackboardQueueCVED).enqueue(pending(args))
        }
    }
}

/// A number from a JSON-ish value (Int, Double, ...); nil otherwise.
func asDouble(_ v: Value) -> Double? {
    switch v {
    case let d as Double: return d
    case let i as Int: return Double(i)
    case let i as Int64: return Double(i)
    case let i as Int32: return Double(i)
    case let f as Float: return Double(f)
    case is Bool: return nil
    default: return nil
    }
}
