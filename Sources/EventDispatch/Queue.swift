import Foundation

/// Queue-level event ids cycle modulo this (spec queue.md#event-ids).
public let MAX_EVENT_ID = 30000

/// The list under `<name>_queue`: producers append items from any thread,
/// then notify `<name>_cv`.
public final class BlackboardQueue: @unchecked Sendable {
    private let lock = SyncLock()
    private var items: [Item] = []

    public init() {}

    public func add(_ items: [Item]) { lock.locked { self.items.append(contentsOf: items) } }

    /// Takes everything queued, in order.
    public func takeAll() -> [Item] {
        lock.locked {
            defer { items = [] }
            return items
        }
    }

    /// Takes the items `pick` chooses, in order; the rest stay queued.
    public func take(where pick: (Item) -> Bool) -> [Item] {
        lock.locked {
            var taken: [Item] = [], kept: [Item] = []
            for it in items { if pick(it) { taken.append(it) } else { kept.append(it) } }
            items = kept
            return taken
        }
    }

    /// A copy of what is queued.
    public var snapshot: [Item] { lock.locked { items } }

    public var count: Int { lock.locked { items.count } }

    public var isEmpty: Bool { count == 0 }
}

/// The queue level (spec trunk.md#blackboardqueuecved): the reference's
/// `BlackboardQueueCVED(blackboard, name)`. Producers append items to
/// `blackboard["<name>_queue"]` and notify `blackboard["<name>_cv"]` (or
/// call `enqueue`); `run` drains the whole queue on each wake.
///
/// Hooks, for subclasses and branches: `idle`, `priorCb` (false closes the
/// gate this cycle), `drain`, `doDispatch`, `postCb`, `afterDrain`.
/// `enqueue`, `start` and `stop` are plain functions, safe to call from any
/// thread (a camera callback, the main actor).
open class BlackboardQueueCVED: EventDispatch, @unchecked Sendable {
    public private(set) var name: String = ""
    public private(set) var hbKey: String = ""
    public private(set) var cvName: String = ""
    public private(set) var queueName: String = ""

    private let idLock = SyncLock()
    private var eventIdMax = 0
    private let startLock = SyncLock()
    private var running: Task<Void, Never>?

    public init(blackboard: Blackboard, name: String) {
        super.init(blackboard: blackboard, edId: name + "_dispatch")
        registerBlackboardAssets(blackboard, name)
    }

    /// Creates (if absent) `<name>_hb`, `<name>_cv` and `<name>_queue`. Levels add their own.
    open func registerBlackboardAssets(_ blackboard: Blackboard, _ name: String) {
        self.name = name
        hbKey = name + "_hb"
        _ = blackboard.getOrPut(hbKey) { true }
        cvName = name + "_cv"
        _ = blackboard.getOrPut(cvName) { Condition() }
        queueName = name + "_queue"
        _ = blackboard.getOrPut(queueName) { BlackboardQueue() }
    }

    /// `<name>_queue`.
    public var queue: BlackboardQueue { blackboard![queueName] as! BlackboardQueue }

    /// `<name>_cv`.
    public var cv: Condition { blackboard![cvName] as! Condition }

    /// Ids cycle modulo `MAX_EVENT_ID`.
    open override func reserveEventId() -> Int {
        idLock.locked {
            defer { eventIdMax = (eventIdMax + 1) % MAX_EVENT_ID }
            return eventIdMax
        }
    }

    open override func releaseEventId(_ eventId: Int) {}

    // MARK: hooks

    /// True when there is no work, so `run` may wait.
    open func idle(_ blackboard: Blackboard) async -> Bool {
        (blackboard[queueName] as! BlackboardQueue).isEmpty
    }

    /// Before each drain; returning false closes the gate for this cycle.
    open func priorCb(_ blackboard: Blackboard) async -> Bool { true }

    /// Takes every queued item, in order, and passes each to `doDispatch`.
    open func drain(_ blackboard: Blackboard) async {
        let q = blackboard[queueName] as! BlackboardQueue
        while true {
            let batch = q.takeAll()
            if batch.isEmpty { return }
            for it in batch where !(await doDispatch(blackboard, it)) {
                internalLog("failed dispatching \(it)")
            }
        }
    }

    /// Deserializes, constructs and dispatches one item; false (logged) on any failure.
    open func doDispatch(_ blackboard: Blackboard, _ item: Item) async -> Bool {
        queueDoDispatch(blackboard, item)
    }

    /// The queue level's `doDispatch`, which no override replaces: levels call it to dispatch threaded.
    public final func queueDoDispatch(_ blackboard: Blackboard, _ item: Item) -> Bool {
        do {
            guard let first = item.first else { throw EventDispatchError("empty item") }
            guard let name = first as? String else { throw EventDispatchError("item name \(String(describing: first)) is not a string") }
            guard let type = blackboard[name] as? Event.Type else { throw EventDispatchError("no event type registered as \(name)") }
            let d = try type.deserialize(self, blackboard, Array(item.dropFirst()))
            let event = type.init(eventId: d.eventId, blackboard: d.blackboard)
            event.registryName = name
            try dispatch(event, d.args)
            return true
        } catch {
            logger(.warn, "\(edId ?? name): failed dispatch \(item)", error)
            return false
        }
    }

    /// After the drain, in the same cycle.
    open func postCb(_ blackboard: Blackboard) async {}

    /// Once per cycle, after the drain; `gateOpen` is `priorCb`'s verdict.
    open func afterDrain(_ blackboard: Blackboard, _ gateOpen: Bool) async {}

    // MARK: the drain loop

    private func hb(_ blackboard: Blackboard) -> Bool { blackboard[hbKey] as? Bool == true }

    /// The drain loop: wait while `idle`, then one cycle -- `priorCb`, and
    /// if the gate is open `drain` and `postCb` -- then `afterDrain`.
    /// Returns once `<name>_hb` is false and there is no work left.
    open func run(_ blackboard: Blackboard, prefix: String? = nil) async {
        let cv = blackboard[cvName] as! Condition
        while hb(blackboard) {
            while true {
                let seen = cv.generation
                if !hb(blackboard) { break }               // shutting down: look once more, then return
                if !(await idle(blackboard)) { break }     // work to do
                await cv.wait(seen: seen)
                if Task.isCancelled { return }
            }
            if await idle(blackboard) { break }  // woken by the shutdown, with no work left
            let gateOpen = await priorCb(blackboard)
            if gateOpen {
                await drain(blackboard)
                await postCb(blackboard)
            }
            await afterDrain(blackboard, gateOpen)
            if Task.isCancelled { return }
        }
    }

    // MARK: conveniences

    /// Appends items to `<name>_queue` and notifies `<name>_cv`. Never blocks; safe from any thread.
    public func enqueue(_ items: Item...) { enqueueAll(items) }

    /// Appends items in one batch.
    public func enqueueAll(_ items: [Item]) {
        if items.isEmpty { return }
        queue.add(items)
        cv.notifyAll()
    }

    /// Wakes `run` to look at `idle` and the gate again.
    public func notify() { cv.notifyAll() }

    /// Items queued and not yet drained. Never blocks.
    public var queueLength: Int { queue.count }

    /// Runs `run` in a task (once); returns it.
    @discardableResult
    public func start() -> Task<Void, Never> {
        startLock.locked {
            if let r = running { return r }
            blackboard![hbKey] = true
            let bb = blackboard!
            let t = Task.detached { [self] in await self.run(bb) }
            running = t
            return t
        }
    }

    /// Sets `<name>_hb` false and wakes `run`, which returns once idle.
    /// Events are not interrupted (see `close`).
    public func stop() {
        blackboard![hbKey] = false
        notify()
    }

    /// Waits until `run` has returned.
    public func join() async {
        await startLock.locked { running }?.value
    }

    /// Cancels the drain loop and every event still running.
    open override func close() {
        startLock.locked { running }?.cancel()
        notify()
        super.close()
    }
}
