import Foundation

/// The status a cleared CS wait is released with; its CSWait enqueues nothing (spec cs.md#clear).
public let CLEARED_STATUS = -1

/// The blackboard key of the CS state (the reference's `volatile`).
public let VOLATILE_KEY = "volatile"

/// Normalizes a lefts string: split on ",", deduplicated, sorted. The
/// identifier is the normalized lefts joined with "," (spec cs.md#lefts).
public func parseLefts(_ s: String) -> (lefts: [String], identifier: String) {
    let lefts = Array(Set(s.split(separator: ",", omittingEmptySubsequences: false).map(String.init))).sorted()
    return (lefts, lefts.joined(separator: ","))
}

/// The CS registry, kept on the blackboard under `volatile` and shared by
/// every CS dispatch on that blackboard (the reference's cs_registry,
/// cs_set, cs_pending and cs_cv). One lock guards it all.
public final class CsState: @unchecked Sendable {
    let lock = SyncLock()
    var csRegistry: [String: CompositeSemaphore] = [:]  // left -> semaphore
    var csSet: Set<String> = []                         // identifiers of live CSWaits
    var csPending: [String: Int] = [:]                  // dispatched CSWaits not yet waiting
    var users: [CompositeSemaphore: Int] = [:]

    /// Notified whenever a CSWait registers.
    public let csCv = Condition()

    public init() {}

    /// Counts one CSWait on `identifier` as waiting (or as never going to), and wakes waiters.
    public func registered(_ identifier: String) {
        lock.locked {
            let n = csPending[identifier] ?? 0
            if n <= 1 { csPending[identifier] = nil } else { csPending[identifier] = n - 1 }
        }
        csCv.notifyAll()
    }

    /// Whether any of these identifiers has a CSWait not yet waiting.
    public func outstanding<S: Sequence>(_ ids: S) -> Bool where S.Element == String {
        lock.locked { ids.contains { (csPending[$0] ?? 0) > 0 } }
    }

    /// The composite semaphore registered for `left`, if any.
    public func semaphore(_ left: String) -> CompositeSemaphore? { lock.locked { csRegistry[left] } }
}

/// The CS state on a blackboard, created if absent.
public func volatileOf(_ blackboard: Blackboard) -> CsState { blackboard.getOrPut(VOLATILE_KEY) { CsState() } }

/// The CS level (spec trunk.md#csbqcved): the reference's
/// `CSBQCVED(blackboard, name)`. Its `priorCb` is the CS gate. Registers
/// `CSWait` and `CSRelease` on the blackboard if they are absent.
open class CSBQCVED: BlackboardQueueCVED, @unchecked Sendable {
    open override func registerBlackboardAssets(_ blackboard: Blackboard, _ name: String) {
        super.registerBlackboardAssets(blackboard, name)
        _ = volatileOf(blackboard)
        if !blackboard.contains("CSWait") { blackboard["CSWait"] = CSWait.self }
        if !blackboard.contains("CSRelease") { blackboard["CSRelease"] = CSRelease.self }
    }

    /// The CS partition (the reference's `_dispatch_cs_waits`): takes this
    /// cycle's CSWaits out of the queue, rejects overlapping ones, and
    /// dispatches the rest on the threaded vehicle (the queue level's
    /// doDispatch, never an override). Returns the accepted identifiers.
    open func dispatchCsWaits(_ blackboard: Blackboard) -> [String] {
        let s = volatileOf(blackboard)
        let waits = (blackboard[queueName] as! BlackboardQueue).take { ($0.first as? String) == "CSWait" }
        var accepted: [(Item, String)] = []
        var claimed = Set<String>()   // lefts of CSWaits accepted in this batch
        var batchIds = Set<String>()  // their identifiers
        s.lock.locked {
            for it in waits {
                guard it.count > 1, let raw = it[1] as? String else {
                    internalLog("malformed CSWait \(it)")
                    continue
                }
                let (lefts, identifier) = parseLefts(raw)
                if s.csSet.contains(identifier) || batchIds.contains(identifier) {
                    // exactly the same lefts: joins
                } else if lefts.contains(where: { s.csRegistry[$0] != nil || claimed.contains($0) }) {
                    internalLog("left overlap caught, rejecting CSWait \(identifier)")
                    continue
                } else {
                    claimed.formUnion(lefts)
                    batchIds.insert(identifier)
                }
                accepted.append((it, identifier))
            }
            for (_, id) in accepted { s.csPending[id, default: 0] += 1 }
        }
        for (it, id) in accepted where !queueDoDispatch(blackboard, it) {
            s.registered(id)  // never started: never registers
        }
        return accepted.map { $0.1 }
    }

    /// The CS gate: this cycle's CSWaits dispatch first, and the rest of the
    /// queue waits until every accepted one is waiting on its semaphore.
    open override func priorCb(_ blackboard: Blackboard) async -> Bool {
        await Handoff.at("gate")
        let ids = dispatchCsWaits(blackboard)
        await Handoff.at("gate.wait")
        let s = volatileOf(blackboard)
        while true {
            let seen = s.csCv.generation
            if !s.outstanding(ids) { break }
            await s.csCv.wait(seen: seen)
            if Task.isCancelled { break }
        }
        await Handoff.at("gate.open")
        return true
    }

    /// Releases waiting CSWaits with `CLEARED_STATUS`: all, or those on left `key`'s semaphore.
    open func clearCsWaits(_ blackboard: Blackboard, key: String? = nil) {
        let s = volatileOf(blackboard)
        let sems: Set<CompositeSemaphore> = s.lock.locked {
            Set(s.csRegistry.filter { key == nil || $0.key == key }.values)
        }
        for sem in sems { sem.releaseAll(CLEARED_STATUS) }
    }

    /// The composite semaphore registered for `left`, if any.
    public func semaphore(_ left: String) -> CompositeSemaphore? { volatileOf(blackboard!).semaphore(left) }
}

private func csOf(_ ed: EventDispatch) throws -> CsState {
    guard let s = ed.blackboard?[VOLATILE_KEY] as? CsState else {
        throw EventDispatchError("this dispatch has no CS (a CSBQCVED level)")
    }
    return s
}

/// Holds a pending item until every one of its lefts has been released
/// (spec cs.md#cswait). Item: `["CSWait", lefts, requester, <pending item...>]`.
public final class CSWait: CommonEvent, @unchecked Sendable {
    private let lock = SyncLock()
    private var state: CsState?
    private var lefts: [String] = []
    private var identifier = ""
    private var sem: CompositeSemaphore?
    private var status: Value = nil
    private var cleaned = false
    private var signalled = false

    public override func dispatch(_ ed: EventDispatch, _ args: [Value]) async throws -> Value {
        let s = try csOf(ed)
        lock.locked { state = s }
        defer { signal(ed) }  // however dispatch ends, the gate must not wait for it
        guard args.count >= 2 else { throw EventDispatchError("CSWait: want lefts, requester, pending item") }
        guard let raw = args[0] as? String else { throw EventDispatchError("CSWait: lefts \(String(describing: args[0])) is not a string") }
        let (ls, id) = parseLefts(raw)
        let requester = args[1].map { "\($0)" } ?? "nil"
        // join or create, in one step; take a share until cleanup
        let semaphore: CompositeSemaphore = s.lock.locked {
            let existing = s.csSet.contains(id) ? s.csRegistry[ls[0]] : nil
            let sem = existing ?? {
                let created = CompositeSemaphore(ls)
                s.csSet.insert(id)
                for l in ls { s.csRegistry[l] = created }
                return created
            }()
            s.users[sem, default: 0] += 1
            return sem
        }
        lock.locked {
            lefts = ls
            identifier = id
            sem = semaphore
        }
        do {
            let st = try await semaphore.acquire(requester) { [self] in self.signal(ed) }
            lock.locked { status = st }
        } catch {
            await cleanup()
            throw error
        }
        return nil
    }

    private func signal(_ ed: EventDispatch) {
        let (go, s, id): (Bool, CsState?, String) = lock.locked {
            if signalled { return (false, nil, "") }
            signalled = true
            return (true, state, identifier)
        }
        guard go else { return }
        s?.registered(id)
        (ed as? BlackboardQueueCVED)?.notify()
    }

    /// Gives back this CSWait's share (once); the last user removes the registration.
    private func cleanup() async {
        let got: (CsState, CompositeSemaphore, [String], String)? = lock.locked {
            guard let s = state, let semaphore = sem, !cleaned else { return nil }
            cleaned = true
            return (s, semaphore, lefts, identifier)
        }
        guard let (s, semaphore, lefts, identifier) = got else { return }
        await Handoff.at("cswait.cleanup")
        s.lock.locked {
            let n = (s.users[semaphore] ?? 1) - 1
            if n > 0 {
                s.users[semaphore] = n
                return  // a later CSWait still uses it
            }
            s.users[semaphore] = nil
            let owned = s.csRegistry[lefts[0]] === semaphore
            for l in lefts where s.csRegistry[l] === semaphore { s.csRegistry[l] = nil }
            if owned { s.csSet.remove(identifier) }
        }
    }

    public override func finish(_ ed: EventDispatch, _ args: [Value]) async throws {
        await cleanup()
        if let st = lock.locked({ status }), asInt(st) == CLEARED_STATUS { return }
        (ed as! BlackboardQueueCVED).enqueue(Array(args.dropFirst(2)))
    }
}

/// Releases lefts (spec cs.md#csrelease). Item: `["CSRelease", lefts, <unused>, status]`.
public final class CSRelease: CommonEvent, @unchecked Sendable {
    public override func dispatch(_ ed: EventDispatch, _ args: [Value]) async throws -> Value {
        let s = try csOf(ed)
        guard args.count == 3 else { throw EventDispatchError("CSRelease: want 3 arguments, got \(args.count)") }
        guard let raw = args[0] as? String else { throw EventDispatchError("CSRelease: lefts \(String(describing: args[0])) is not a string") }
        guard let status = asInt(args[2]) else { throw EventDispatchError("CSRelease: status \(String(describing: args[2])) is not an integer") }
        await Handoff.at("semaphore.release")
        let (ls, _) = parseLefts(raw)
        let sems = s.lock.locked { ls.map { ($0, s.csRegistry[$0]) } }
        for (l, sem) in sems { sem?.releaseNow(l, status: status) }
        return nil
    }
}

/// An integer from a JSON-ish number (Int, Int64, a whole Double); nil otherwise.
func asInt(_ v: Value) -> Int? {
    switch v {
    case let i as Int: return i
    case let i as Int64: return Int(i)
    case let i as Int32: return Int(i)
    case let d as Double: return d == d.rounded() ? Int(d) : nil
    case let f as Float: return f == f.rounded() ? Int(f) : nil
    default: return nil
    }
}
