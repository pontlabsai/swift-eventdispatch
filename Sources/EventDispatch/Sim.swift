import Foundation

/// A dispatch with a clock: the sim and wall-clock levels.
public protocol Clocked: AnyObject {
    var now: Double { get }
}

/// An event that reads its dispatch's clock (the reference's
/// `ClockedEvent`): the dispatch stamps `startedAt` and `quotedDuration`.
open class ClockedEvent: Event, @unchecked Sendable {
    private let clockLock = SyncLock()
    private var _startedAt: Double?
    private var _quoted: Double?

    public var startedAt: Double? {
        get { clockLock.locked { _startedAt } }
        set { clockLock.locked { _startedAt = newValue } }
    }

    public var quotedDuration: Double? {
        get { clockLock.locked { _quoted } }
        set { clockLock.locked { _quoted = newValue } }
    }

    /// The dispatch's clock.
    public func now() -> Double? { (eventDispatch as? Clocked)?.now }

    /// Clock time since the event started.
    public func elapsed() -> Double? {
        guard let n = now(), let s = startedAt else { return nil }
        return n - s
    }

    /// Elapsed over quoted duration, when there is a positive quote.
    public func progress() -> Double? {
        guard let e = elapsed(), let q = quotedDuration, q > 0 else { return nil }
        return e / q
    }
}

/// An event on the sim clock (the reference's `SimEvent`): `dispatch`
/// returns the duration (a number >= 0) and keeps the arguments; `finish`
/// is the completion step.
open class SimEvent: ClockedEvent, @unchecked Sendable {}

private struct Scheduled {
    let at: Double
    let seq: Int
    let event: Event
    let args: [Value]
}

/// Completions fired between yields, so a long run never starves other tasks.
private let YIELD_EVERY = 256

/// The sim level (spec trunk.md#simclockcsbqcved): the reference's
/// `SimClockCSBQCVED(blackboard, name)`. Its clock, `now`, starts at 0 and
/// moves only when an event completes; `run` fires one completion per
/// cycle, soonest first, ties in quote order. A subclass that steps an
/// engine overrides `stepWorld` and `engineAttached`.
open class SimClockCSBQCVED: CSBQCVED, Clocked, @unchecked Sendable {
    private let simLock = SyncLock()
    private var _now = 0.0
    private var pending: [Int: Scheduled] = [:]
    private var seq = 0
    private var csOutstanding: Set<String> = []
    private var fired = 0

    public var now: Double {
        get { simLock.locked { _now } }
        set { simLock.locked { _now = newValue } }
    }

    /// Quotes the event inline and schedules its completion; the CS pair dispatches threaded.
    open override func doDispatch(_ blackboard: Blackboard, _ item: Item) async -> Bool {
        if let n = item.first as? String, n == "CSWait" || n == "CSRelease" { return queueDoDispatch(blackboard, item) }
        do {
            guard let first = item.first else { throw EventDispatchError("empty item") }
            guard let name = first as? String else { throw EventDispatchError("item name \(String(describing: first)) is not a string") }
            guard let type = blackboard[name] as? Event.Type else { throw EventDispatchError("no event type registered as \(name)") }
            let d = try type.deserialize(self, blackboard, Array(item.dropFirst()))
            let event = type.init(eventId: d.eventId, blackboard: d.blackboard)
            event.registryName = name
            guard dispatchSwitch else { throw EventDispatchError("dispatch switch is off") }
            event.eventDispatch = self
            // dispatch's return is the duration: it quotes and keeps the arguments
            let quote = try await event.dispatch(self, d.args)
            guard let duration = asDouble(quote), duration.isFinite, duration >= 0 else {
                throw EventDispatchError("sim-time protocol: dispatch() must return a duration >= 0, got \(String(describing: quote))")
            }
            let t = now
            if let c = event as? ClockedEvent {
                c.startedAt = t
                c.quotedDuration = duration
            }
            simLock.locked {
                pending[event.getId()] = Scheduled(at: t + duration, seq: seq, event: event, args: d.args)
                seq += 1
            }
            return true
        } catch {
            logger(.warn, "\(edId ?? name): failed dispatch \(item)", error)
            return false
        }
    }

    /// Steps the world from `fromT` to `toT`. Base: no world. Engine adapters override it, and `engineAttached`.
    open func stepWorld(_ fromT: Double, _ toT: Double) async {}

    /// Whether `stepWorld` steps an engine: then a settled clock cannot move back. Override with `stepWorld`.
    open var engineAttached: Bool { false }

    /// Fires the soonest scheduled completion; its event id, or nil.
    @discardableResult
    open func advanceOne() async -> Int? {
        // taking it is one step: a cancel from now on is a no-op
        let next: Scheduled? = simLock.locked {
            guard let n = pending.values.min(by: { ($0.at, $0.seq) < ($1.at, $1.seq) }) else { return nil }
            pending[n.event.getId()] = nil
            return n
        }
        guard let next else { return nil }
        await stepWorld(now, next.at)
        now = next.at
        registerLive(next.event.getId(), Task {})
        await Handoff.at("finish")
        await dispatchFinish(next.event, next.args)
        let f = simLock.locked { () -> Int in fired += 1; return fired }
        if f % YIELD_EVERY == 0 { await Task.yield() }
        return next.event.getId()
    }

    /// Removes a scheduled completion; its event and arguments, or nil.
    public func takePending(_ eventId: Int) -> (Event, [Value])? {
        simLock.locked { pending.removeValue(forKey: eventId) }.map { ($0.event, $0.args) }
    }

    /// Removes a scheduled completion: the event never finishes. An unknown id does nothing.
    @discardableResult
    open func cancel(_ eventId: Int) -> Bool { takePending(eventId) != nil }

    public func hasPending() -> Bool { simLock.locked { !pending.isEmpty } }

    /// Completions scheduled and not yet fired or cancelled.
    public var scheduledEvents: Int { simLock.locked { pending.count } }

    /// Clock time until the next scheduled completion, or nil.
    public func timeToNext() -> Double? {
        simLock.locked { pending.values.map(\.at).min().map { $0 - _now } }
    }

    /// The CS gate as a verdict: false while an accepted CSWait is not yet
    /// waiting; never blocks. Once open, CSReleases dispatch threaded.
    open override func priorCb(_ blackboard: Blackboard) async -> Bool {
        await Handoff.at("gate")
        let ids = dispatchCsWaits(blackboard)
        let s = volatileOf(blackboard)
        let all = simLock.locked { () -> [String] in csOutstanding.formUnion(ids); return Array(csOutstanding) }
        let still = all.filter { s.outstanding([$0]) }
        simLock.locked { csOutstanding = Set(still) }
        if !still.isEmpty { return false }
        let releases = (blackboard[queueName] as! BlackboardQueue).take { ($0.first as? String) == "CSRelease" }
        for r in releases { _ = queueDoDispatch(blackboard, r) }
        return true
    }

    /// Idle only when nothing is queued and nothing is scheduled.
    open override func idle(_ blackboard: Blackboard) async -> Bool {
        (blackboard[queueName] as! BlackboardQueue).isEmpty && !hasPending()
    }

    /// Fires one completion per cycle; gated with nothing scheduled, waits for a registration.
    open override func afterDrain(_ blackboard: Blackboard, _ gateOpen: Bool) async {
        if hasPending() { await advanceOne() }
        else if !gateOpen { _ = await volatileOf(blackboard).csCv.wait(timeout: 0.1) }
    }
}
