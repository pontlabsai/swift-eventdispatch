import Foundation

/// The blackboard key of the recordings field (spec recording.md#blackboard-keys).
public let RECORDINGS_KEY = "recordings"

/// The outcome of a preempted event's record.
public let PREEMPTED = "PREEMPTED"

/// A record (spec schemas/record.schema.json): field name to value.
public typealias Record = [String: Value]

/// The recordings field: a buffer with exactly one consumer. Safe for concurrent use.
public final class RecordingLog: @unchecked Sendable {
    private let lock = SyncLock()
    private var records: [Record] = []
    private let arrived = Condition()

    public init() {}

    public func append(_ r: Record) {
        lock.locked { records.append(r) }
        arrived.notifyAll()
    }

    /// Suspends until a record is buffered (or `timeout` seconds pass), then takes everything buffered.
    public func take(timeout: Double? = nil) async -> [Record] {
        let seen = arrived.generation
        if pending == 0 {
            if let timeout { _ = await arrived.wait(seen: seen, timeout: timeout) }
            else { await arrived.wait(seen: seen) }
        }
        return lock.locked {
            defer { records = [] }
            return records
        }
    }

    /// Records buffered now (not yet taken).
    public var pending: Int { lock.locked { records.count } }

    /// Everything buffered; does not consume.
    public var snapshot: [Record] { lock.locked { records } }
}

/// An event that opts in to recording (spec recording.md): the reference's
/// `RecordingEvent`. Subclasses override `dispatch` (the quote, on the sim
/// clock) and `runOutcome`, and optionally `onPreempt`; never `finish`. Its
/// deserialize accepts an item with no arguments.
open class RecordingEvent: ClockedEvent, @unchecked Sendable {
    private let recLock = SyncLock()
    private var _wake = true
    private var _actual: Double?
    private var _outcome: Value = nil
    private let preempt = Deferred<Void>()

    /// Whether this record requests the consumer's attention.
    public var wake: Bool {
        get { recLock.locked { _wake } }
        set { recLock.locked { _wake = newValue } }
    }

    /// Set when the outcome consumed less than quoted (sim clock settling).
    public var actualDuration: Double? {
        get { recLock.locked { _actual } }
        set { recLock.locked { _actual = newValue } }
    }

    /// The outcome a wall-clock run produced.
    public internal(set) var outcome: Value {
        get { recLock.locked { _outcome } }
        set { recLock.locked { _outcome = newValue } }
    }

    /// The recording deserialize: zero arguments allowed.
    open override class func deserialize(_ ed: EventDispatch, _ blackboard: Blackboard, _ tokens: [Value]) throws -> Deserialized {
        Deserialized(eventId: ed.reserveEventId(), blackboard: blackboard, args: tokens)
    }

    /// Keeps the arguments and returns a duration quote; the default quotes nothing (wall clock only).
    open override func dispatch(_ ed: EventDispatch, _ args: [Value]) async throws -> Value { nil }

    /// The work: produces and applies the outcome, and returns it.
    open func runOutcome(_ ed: EventDispatch, _ args: [Value]) async throws -> Value { nil }

    /// Called when preempted; may set `wake`; may return notes. Must not change world state.
    open func onPreempt(_ ed: EventDispatch) -> [String: Value]? { nil }

    /// Only reached on a dispatch that does not record: runs the outcome.
    open override func finish(_ ed: EventDispatch, _ args: [Value]) async throws {
        _ = try await runOutcome(ed, args)
    }

    /// True once the dispatch has asked this event to stop.
    public func preemptRequested() -> Bool { preempt.isCompleted }

    /// Suspends until a preempt is requested (true), or `timeout` seconds pass (false).
    @discardableResult
    public func waitPreempt(timeout: Double? = nil) async -> Bool {
        let p = preempt
        guard let timeout else {
            _ = try? await p.wait()
            return p.isCompleted
        }
        return await withTimeout(timeout) { _ = try? await p.wait() } != nil && p.isCompleted
    }

    public func requestPreempt() { preempt.complete(()) }
}

/// The reference's `RecordingMixin`: writes a record when a recording event
/// completes, on any clock. Each clock's dispatch implements `clockNow` and
/// `outcomeOf`, optionally `clockFields`, `wasPreempted` and `settle`, and
/// calls `recordingDispatchFinish` from its `dispatchFinish`.
public protocol RecordingMixin: EventDispatch {
    func clockNow() -> Double
    func outcomeOf(_ event: RecordingEvent, _ args: [Value]) async throws -> Value
    func clockFields(_ event: RecordingEvent) -> Record
    func wasPreempted(_ event: RecordingEvent) -> Bool
    func settle(_ event: RecordingEvent)
}

extension RecordingMixin {
    /// `blackboard["recordings"]`.
    public var recordings: RecordingLog { blackboard![RECORDINGS_KEY] as! RecordingLog }

    @discardableResult
    public func record(_ event: RecordingEvent, _ args: [Value], _ outcome: Value, _ fields: Record = [:]) -> Record {
        var r: Record = [
            "event_id": event.getId(),
            "event": eventName(of: event),
            "args": args,
            "started_at": event.startedAt,
            "t": clockNow(),
        ]
        r.merge(clockFields(event)) { _, b in b }
        r["wake"] = event.wake
        r["outcome"] = .some(outcome)
        if let a = event.actualDuration { r["actual_duration"] = a }
        r.merge(fields) { _, b in b }
        recordings.append(r)
        return r
    }

    @discardableResult
    public func recordPreempted(_ event: RecordingEvent, _ args: [Value], _ fields: Record = [:]) -> Record {
        var f: Record = [:]
        if let notes = event.onPreempt(self), !notes.isEmpty { f["notes"] = notes }
        let elapsed = event.startedAt.map { clockNow() - $0 }
        f["elapsed"] = .some(elapsed)
        if let q = event.quotedDuration, q != 0, let e = elapsed { f["progress"] = e / q }
        f.merge(fields) { _, b in b }
        return record(event, args, PREEMPTED, f)
    }

    /// The reference's `RecordingMixin.dispatch_finish` for a recording
    /// event: record its outcome (or PREEMPTED), settle the clock. The
    /// caller unregisters the event and releases its id afterwards.
    public func recordingDispatchFinish(_ event: RecordingEvent, _ args: [Value]) async {
        if event.dispatchFailed {
            _ = wasPreempted(event)  // forget it as live
            return
        }
        let outcome: Value
        do {
            outcome = try await outcomeOf(event, args)
        } catch {
            logException("run_outcome", event, error)
            _ = wasPreempted(event)
            return
        }
        if wasPreempted(event) {
            recordPreempted(event, args, ["partial_outcome": .some(outcome)])
        } else {
            record(event, args, outcome)
            settle(event)
        }
    }
}

/// Recording on the sim clock: the reference's
/// `SimClockRecordingDispatch(blackboard, name)`. A recording event's
/// `runOutcome` runs at completion time; its record carries the quote.
open class SimClockRecordingDispatch: SimClockCSBQCVED, RecordingMixin, @unchecked Sendable {
    open override func registerBlackboardAssets(_ blackboard: Blackboard, _ name: String) {
        super.registerBlackboardAssets(blackboard, name)
        _ = blackboard.getOrPut(RECORDINGS_KEY) { RecordingLog() }
    }

    public func clockNow() -> Double { now }

    public func outcomeOf(_ event: RecordingEvent, _ args: [Value]) async throws -> Value {
        try await event.runOutcome(self, args)
    }

    public func clockFields(_ event: RecordingEvent) -> Record { ["duration": event.quotedDuration ?? 0.0] }

    public func wasPreempted(_ event: RecordingEvent) -> Bool { false }

    open override func dispatchFinish(_ event: Event, _ args: [Value]) async {
        guard let rec = event as? RecordingEvent else { return await super.dispatchFinish(event, args) }
        await recordingDispatchFinish(rec, args)
        unregisterLive(event.getId())
        releaseEventId(event.getId())
    }

    /// Settles the clock back to started_at + actual_duration (spec recording.md#settling).
    public func settle(_ event: RecordingEvent) {
        guard let actual = event.actualDuration, let started = event.startedAt else { return }
        let settled = started + actual
        if settled >= now { return }  // at or beyond the quote: recorded, never settled
        if engineAttached {
            logger(.error, "\(edId ?? name): cannot settle the clock for \(eventName(of: event))@\(event.getId()) back from \(now) to \(settled): stepWorld() steps an engine, which has already stepped to the quote", nil)
            return
        }
        if let next = timeToNext(), now + next < settled { return }
        now = settled
    }

    /// A cancelled recording event's PREEMPTED record is written now.
    @discardableResult
    open override func cancel(_ eventId: Int) -> Bool {
        guard let (event, args) = takePending(eventId) else { return false }
        if let rec = event as? RecordingEvent { recordPreempted(rec, args) }
        return true
    }
}

/// Recording on the wall clock: the reference's
/// `WallClockRecordingDispatch(blackboard, name)`. A recording event's
/// `dispatch` runs first (its quote is ignored), then `runOutcome`; the
/// record is written when it returns. `now` is monotonic seconds.
open class WallClockRecordingDispatch: CSBQCVED, Clocked, RecordingMixin, @unchecked Sendable {
    private let origin = ProcessInfo.processInfo.systemUptime
    private let wallLock = SyncLock()
    private var live: [Int: RecordingEvent] = [:]
    private var cancelled: Set<Int> = []

    public var now: Double { ProcessInfo.processInfo.systemUptime - origin }

    open override func registerBlackboardAssets(_ blackboard: Blackboard, _ name: String) {
        super.registerBlackboardAssets(blackboard, name)
        _ = blackboard.getOrPut(RECORDINGS_KEY) { RecordingLog() }
    }

    public func clockNow() -> Double { now }

    public func clockFields(_ event: RecordingEvent) -> Record { [:] }

    public func settle(_ event: RecordingEvent) {}

    open override func dispatch(_ event: Event, _ args: [Value]) throws {
        guard let rec = event as? RecordingEvent else { return try super.dispatch(event, args) }
        guard dispatchSwitch else { throw EventDispatchError("dispatch switch is off") }
        rec.eventDispatch = self
        rec.startedAt = now
        let id = rec.getId()
        wallLock.locked { live[id] = rec }
        // registered before the task can finish (and unregister itself)
        let gate = Deferred<Void>()
        let task = Task.detached { [self] in
            _ = try? await gate.wait()
            await Handoff.at("dispatch")
            rec.dispatchFailed = false
            do {
                _ = try await rec.dispatch(self, args)  // keeps the arguments; the quote is ignored
                rec.outcome = try await rec.runOutcome(self, args)
            } catch {
                rec.dispatchFailed = true
                if !(error is CancellationError) { self.logException("run_outcome", rec, error) }
            }
            await Handoff.at("finish")
            await self.dispatchFinish(rec, args)
        }
        registerLive(id, task)
        gate.complete(())
    }

    open override func dispatchFinish(_ event: Event, _ args: [Value]) async {
        guard let rec = event as? RecordingEvent else { return await super.dispatchFinish(event, args) }
        await recordingDispatchFinish(rec, args)
        unregisterLive(event.getId())
        releaseEventId(event.getId())
    }

    public func outcomeOf(_ event: RecordingEvent, _ args: [Value]) async throws -> Value { event.outcome }

    public func wasPreempted(_ event: RecordingEvent) -> Bool {
        wallLock.locked {
            live[event.getId()] = nil
            return cancelled.remove(event.getId()) != nil
        }
    }

    /// Asks a running recording event to stop; its PREEMPTED record is written when it returns.
    @discardableResult
    open func cancel(_ eventId: Int) -> Bool {
        let event: RecordingEvent? = wallLock.locked {
            guard let e = live[eventId] else { return nil }
            cancelled.insert(eventId)
            return e
        }
        guard let event else { return false }
        event.requestPreempt()
        return true
    }

    /// Recording events running now.
    public var runningRecordings: [Int] { wallLock.locked { Array(live.keys) } }
}
