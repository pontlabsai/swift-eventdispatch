import Foundation
import XCTest
@testable import EventDispatch

/// Runs the eventdispatch-spec conformance scenarios (spec/ submodule,
/// conformance/README.md) against this package.
///
/// Environment: SPEC (path to an eventdispatch-spec checkout; default the
/// submodule), STRESS (N runs per scenario with random delays at every
/// hand-off), SEED, MAXDELAY (ms, default 5), ONLY (a scenario id prefix).
final class ConformanceTests: XCTestCase {
    static let implemented: Set<String> = ["queue", "cs", "timed", "sim", "recording"]

    func testQueueProfile() async throws { try await runProfile("queue") }
    func testCSProfile() async throws { try await runProfile("cs") }
    func testTrunk() async throws { try await runProfile("trunk") }
    func testTimedProfile() async throws { try await runProfile("timed") }
    func testSimProfile() async throws { try await runProfile("sim") }
    func testRecordingProfile() async throws { try await runProfile("recording") }

    private func runProfile(_ dir: String) async throws {
        let root = Conformance.specDir.appendingPathComponent("conformance/scenarios/\(dir)")
        guard FileManager.default.fileExists(atPath: root.path) else {
            throw XCTSkip("no spec at \(root.path) (git submodule update --init)")
        }
        var failures: [String] = [], ran = 0, skipped = 0
        for sc in try Conformance.scenarios(in: root) {
            let id = sc["id"] as! String
            if let only = ProcessInfo.processInfo.environment["ONLY"], !id.hasPrefix(only) { continue }
            guard Self.implemented.contains(sc["profile"] as? String ?? "") else { skipped += 1; continue }
            if let div = sc["divergences"] as? [String: Any?], div["swift-eventdispatch"] != nil { skipped += 1; continue }
            ran += 1
            let reps = max(1, Conformance.stress)
            for rep in 0..<reps {
                if Conformance.stress > 0 { Conformance.reseed("\(Conformance.seed):\(id):\(rep)") }
                let err: String?
                if sc["unit"] as? String == "composite_semaphore" { err = await UnitHarness(sc).run() }
                else if sc["dispatch"] as? String == "core" { err = await CoreHarness(sc).run() }
                else { err = await Harness(sc).run() }
                if let err {
                    failures.append("\(id) rep \(rep) (seed \(Conformance.seed)): \(err)")
                    print("FAIL \(id): \(err)")
                    break
                }
            }
            if failures.last?.hasPrefix(id + " ") != true { print("pass \(id)\(reps > 1 ? " x\(reps)" : "")") }
        }
        print("\(dir): \(ran - failures.count)/\(ran) passed, \(skipped) skipped (profile not implemented)")
        XCTAssert(failures.isEmpty, failures.joined(separator: "\n"))
    }
}

// MARK: - scenario files, values, canonical JSON

enum Conformance {
    static let env = ProcessInfo.processInfo.environment
    static let specDir: URL = env["SPEC"].map { URL(fileURLWithPath: $0) }
        ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("spec")
    static let stress = Int(env["STRESS"] ?? "0") ?? 0
    static let seed = env["SEED"] ?? "1"
    static let maxDelayMs = UInt64(env["MAXDELAY"] ?? "5") ?? 5

    private static let rngLock = NSLock()
    nonisolated(unsafe) private static var rng = SplitMix(seed: 1)

    static func reseed(_ s: String) {
        var h: UInt64 = 1469598103934665603
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        rngLock.lock(); rng = SplitMix(seed: h); rngLock.unlock()
        Handoff.hook = { _ in await jitter() }
    }

    static func jitter() async {
        guard stress > 0 else { return }
        let d = rngLock.withLock { rng.next() % (maxDelayMs + 1) }
        if d > 0 { try? await Task.sleep(nanoseconds: d * 1_000_000) }
    }

    static func scenarios(in dir: URL) throws -> [[String: Any?]] {
        let files = (FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension == "json" }
        return try files.map { try JSONDecoder().decode(J.self, from: Data(contentsOf: $0)).any as! [String: Any?] }
            .sorted { ($0["id"] as! String) < ($1["id"] as! String) }
    }

    /// Canonical JSON text: numbers by value, map keys sorted.
    static func canon(_ v: Any?) -> String {
        guard let v, let u = unwrap(v) else { return "null" }
        return canonValue(u)
    }

    /// Optionals nested in Any (a Value inside an Any?) -> the value, or nil.
    static func unwrap(_ x: Any) -> Any? {
        let m = Mirror(reflecting: x)
        guard m.displayStyle == .optional else { return x }
        guard let inner = m.children.first?.value else { return nil }
        return unwrap(inner)
    }

    private static func canonValue(_ v: Any) -> String {
        switch v {
        case let b as Bool: return b ? "true" : "false"
        case let i as Int: return String(i)
        case let d as Double:
            return d == d.rounded() && abs(d) < 1e15 ? String(Int64(d)) : String(d)
        case let s as String:
            let data = try! JSONEncoder().encode(s)
            return String(data: data, encoding: .utf8)!
        case let a as [Any?]: return "[" + a.map { canon($0) }.joined(separator: ",") + "]"
        case let a as [Value]: return "[" + a.map { canon($0) }.joined(separator: ",") + "]"
        case let m as [String: Any?]:
            return "{" + m.keys.sorted().map { canonValue($0) + ":" + canon(m[$0]!) }.joined(separator: ",") + "}"
        case let m as [String: Value]:
            return "{" + m.keys.sorted().map { canonValue($0) + ":" + canon(m[$0]!) }.joined(separator: ",") + "}"
        default: return canonValue(String(describing: v))
        }
    }

    static func items(_ v: ArraySlice<Value>) -> [Item] { v.compactMap { $0 as? [Value] } }
}

/// JSON as decoded from a scenario: numbers become Double, as elsewhere.
enum J: Decodable {
    case null, bool(Bool), num(Double), str(String), arr([J]), obj([String: J])

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let b = try? c.decode(Bool.self) { self = .bool(b) }
        else if let d = try? c.decode(Double.self) { self = .num(d) }
        else if let s = try? c.decode(String.self) { self = .str(s) }
        else if let a = try? c.decode([J].self) { self = .arr(a) }
        else { self = .obj(try c.decode([String: J].self)) }
    }

    /// For scenario fields.
    var any: Any? {
        switch self {
        case .null: return nil
        case .bool(let b): return b
        case .num(let d): return d
        case .str(let s): return s
        case .arr(let a): return a.map { $0.value }  // arrays are items / trace entries: Sendable values
        case .obj(let o): return o.mapValues { $0.any } as [String: Any?]
        }
    }

    /// For queue items and their arguments.
    var value: Value {
        switch self {
        case .null: return nil
        case .bool(let b): return b
        case .num(let d): return d
        case .str(let s): return s
        case .arr(let a): return a.map { $0.value }
        case .obj(let o): return o.mapValues { $0.value }
        }
    }
}

struct SplitMix {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

// MARK: - fixtures (spec conformance/fixtures.md)

/// The shared trace and the runner's latches, under bb["fx_world"].
final class World: @unchecked Sendable {
    private let lock = NSLock()
    private var trace: [[Value]] = []
    private var latches: [String: Deferred<Void>] = [:]

    func add(_ entry: Value...) { lock.lock(); trace.append(entry); lock.unlock() }
    func snapshot() -> [[Value]] { lock.lock(); defer { lock.unlock() }; return trace }
    func latch(_ key: String) -> Deferred<Void> {
        lock.lock(); defer { lock.unlock() }
        if let l = latches[key] { return l }
        let l = Deferred<Void>(); latches[key] = l; return l
    }
    func open(_ key: String) { latch(key).complete(()) }
    func openAll() { lock.lock(); let all = Array(latches.values); lock.unlock(); all.forEach { $0.complete(()) } }
}

func world(_ e: Event) -> World { e.blackboard!["fx_world"] as! World }
func tag(_ a: [Value]) -> Value { a.first ?? nil }
struct FxError: Error, CustomStringConvertible { let description: String }

class FxLog: CommonEvent, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        await Conformance.jitter(); world(self).add("dispatch", tag(a)); return nil
    }
    override func finish(_ ed: EventDispatch, _ a: [Value]) async throws {
        await Conformance.jitter(); world(self).add("finish", tag(a))
    }
}

final class FxThen: FxLog, @unchecked Sendable {
    override func finish(_ ed: EventDispatch, _ a: [Value]) async throws {
        try await super.finish(ed, a)
        (ed as! BlackboardQueueCVED).enqueueAll(Conformance.items(a.dropFirst()))
    }
}

final class FxId: CommonEvent, @unchecked Sendable {
    override func finish(_ ed: EventDispatch, _ a: [Value]) async throws {
        await Conformance.jitter(); world(self).add("id", tag(a), getId())
    }
}

final class FxFail: FxLog, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        _ = try await super.dispatch(ed, a); throw FxError(description: "FxFail: dispatch error (expected)")
    }
}

final class FxLatch: FxLog, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        _ = try await super.dispatch(ed, a)
        try await world(self).latch("\(a[1]!)").wait()
        return nil
    }
}

final class FxSwitchOff: FxLog, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        _ = try await super.dispatch(ed, a); ed.dispatchSwitch = false; return nil
    }
}

final class FxFinishFail: FxLog, @unchecked Sendable {
    override func finish(_ ed: EventDispatch, _ a: [Value]) async throws {
        await Conformance.jitter()
        (ed as! BlackboardQueueCVED).enqueueAll(Conformance.items(a.dropFirst()))
        world(self).add("finish", tag(a))
        throw FxError(description: "FxFinishFail: finish error (expected)")
    }
}

func clockOf(_ ed: EventDispatch) -> Double { (ed as! Clocked).now }

/// Sim fixtures quote args[1] synchronously.
class FxSimBase: SimEvent, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ a: [Value]) async throws -> Value { a[1] }
}

final class FxSim: FxSimBase, @unchecked Sendable {
    override func finish(_ ed: EventDispatch, _ a: [Value]) async throws {
        await Conformance.jitter()
        world(self).add("finish", tag(a), clockOf(ed))
        (ed as! BlackboardQueueCVED).enqueueAll(Conformance.items(a.dropFirst(2)))
    }
}

final class FxSimCancel: FxSimBase, @unchecked Sendable {
    override func finish(_ ed: EventDispatch, _ a: [Value]) async throws {
        await Conformance.jitter()
        world(self).add("finish", tag(a), clockOf(ed))
        (ed as! SimClockCSBQCVED).cancel(Int(a[2] as! Double))
    }
}

final class FxSimFinishFail: FxSimBase, @unchecked Sendable {
    override func finish(_ ed: EventDispatch, _ a: [Value]) async throws {
        await Conformance.jitter()
        world(self).add("finish", tag(a), clockOf(ed))
        throw FxError(description: "FxSimFinishFail: finish error (expected)")
    }
}

final class FxRec: RecordingEvent, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ a: [Value]) async throws -> Value { a[1] }
    override func runOutcome(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        await Conformance.jitter()
        wake = a[3] as! Bool
        if a.count > 4, let d = a[4] as? Double { actualDuration = d }
        return a[2]
    }
}

final class FxRecPing: RecordingEvent, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ a: [Value]) async throws -> Value { 1 }
    override func runOutcome(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        await Conformance.jitter(); return "PONG"
    }
}

final class FxRecFail: RecordingEvent, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ a: [Value]) async throws -> Value { a[1] }
    override func runOutcome(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        await Conformance.jitter(); throw FxError(description: "FxRecFail: run_outcome error (expected)")
    }
}

final class FxRecWall: RecordingEvent, @unchecked Sendable {
    override func runOutcome(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        await Conformance.jitter(); wake = a[2] as! Bool; return a[1]
    }
}

final class FxRecWallWait: RecordingEvent, @unchecked Sendable {
    override func runOutcome(_ ed: EventDispatch, _ a: [Value]) async throws -> Value {
        world(self).add("dispatch", tag(a))
        await waitPreempt()  // no timeout: ends only by cancel
        await Conformance.jitter()
        return "STOPPED"
    }
    override func onPreempt(_ ed: EventDispatch) -> [String: Value]? {
        wake = false
        return ["note": "stopped"]
    }
}

func fixtureBlackboard() -> Blackboard {
    let bb = Blackboard()
    bb["fx_world"] = World()
    bb["FxLog"] = FxLog.self
    bb["FxThen"] = FxThen.self
    bb["FxId"] = FxId.self
    bb["FxFail"] = FxFail.self
    bb["FxLatch"] = FxLatch.self
    bb["FxSwitchOff"] = FxSwitchOff.self
    bb["FxFinishFail"] = FxFinishFail.self
    bb["FxSim"] = FxSim.self
    bb["FxSimCancel"] = FxSimCancel.self
    bb["FxSimFinishFail"] = FxSimFinishFail.self
    bb["FxRec"] = FxRec.self
    bb["FxRecPing"] = FxRecPing.self
    bb["FxRecFail"] = FxRecFail.self
    bb["FxRecWall"] = FxRecWall.self
    bb["FxRecWallWait"] = FxRecWallWait.self
    bb["CSWait"] = CSWait.self
    bb["CSRelease"] = CSRelease.self
    bb["TimerWait"] = TimerWait.self
    return bb
}

// MARK: - branches of trunk levels (fixtures.md#branches)

final class QueueGateOnce: BlackboardQueueCVED, @unchecked Sendable {
    private let lock = NSLock()
    private var closedOnce = false
    override func priorCb(_ bb: Blackboard) async -> Bool {
        let first = lock.withLock { () -> Bool in defer { closedOnce = true }; return !closedOnce }
        if first { return false }
        return await super.priorCb(bb)
    }
    override func postCb(_ bb: Blackboard) async { (bb["fx_world"] as! World).add("post_cb") }
    override func afterDrain(_ bb: Blackboard, _ gateOpen: Bool) async { (bb["fx_world"] as! World).add("after_drain", gateOpen) }
}

final class QueueRouted: BlackboardQueueCVED, @unchecked Sendable {
    override func doDispatch(_ bb: Blackboard, _ item: Item) async -> Bool {
        await super.doDispatch(bb, (item.first as? String) == "FxAlias" ? ["FxLog"] + item.dropFirst() : item)
    }
}

final class CSTraced: CSBQCVED, @unchecked Sendable {
    override func priorCb(_ bb: Blackboard) async -> Bool {
        (bb["fx_world"] as! World).add("prior_cb")
        return await super.priorCb(bb)
    }
}

final class SimStepped: SimClockCSBQCVED, @unchecked Sendable {
    override func stepWorld(_ fromT: Double, _ toT: Double) async {
        (blackboard!["fx_world"] as! World).add("step", fromT, toT)
    }
}

func makeDispatch(_ kind: String, _ bb: Blackboard) -> BlackboardQueueCVED {
    let d: BlackboardQueueCVED
    switch kind {
    case "queue": d = BlackboardQueueCVED(blackboard: bb, name: "fx")
    case "cs": d = CSBQCVED(blackboard: bb, name: "fx")
    case "queue-gate-once": d = QueueGateOnce(blackboard: bb, name: "fx")
    case "queue-routed": d = QueueRouted(blackboard: bb, name: "fx")
    case "cs-traced": d = CSTraced(blackboard: bb, name: "fx")
    case "sim": d = SimClockCSBQCVED(blackboard: bb, name: "fx")
    case "sim-recording": d = SimClockRecordingDispatch(blackboard: bb, name: "fx")
    case "wall-recording": d = WallClockRecordingDispatch(blackboard: bb, name: "fx")
    case "sim-stepped": d = SimStepped(blackboard: bb, name: "fx")
    default: fatalError("unknown dispatch \(kind)")
    }
    d.logger = Loggers.discard
    return d
}

// MARK: - expectations

func checkTrace(_ trace: [[Value]], _ exp: [String: Any?]) -> String? {
    let canonTrace = trace.map { Conformance.canon($0) }
    func index(_ entry: Any?) -> Int { canonTrace.firstIndex(of: Conformance.canon(entry)) ?? -1 }
    let all = "(trace: \(Conformance.canon(trace)))"
    if let eq = exp["equals"] ?? nil, Conformance.canon(trace) != Conformance.canon(eq) {
        return "trace != expected\n  got:  \(Conformance.canon(trace))\n  want: \(Conformance.canon(eq))"
    }
    for e in (exp["contains"] as? [Any?]) ?? [] where index(e) < 0 { return "trace missing \(Conformance.canon(e)) \(all)" }
    for e in (exp["absent"] as? [Any?]) ?? [] where index(e) >= 0 { return "trace has \(Conformance.canon(e)) \(all)" }
    for pair in (exp["order"] as? [Any?]) ?? [] {
        let p = pair as! [Any?]
        let a = index(p[0]), b = index(p[1])
        if a < 0 || b < 0 || a >= b { return "order \(Conformance.canon(p[0])) < \(Conformance.canon(p[1])) violated \(all)" }
    }
    if let n = (exp["length"] ?? nil) as? Double, trace.count != Int(n) { return "trace length \(trace.count) != \(Int(n)) \(all)" }
    return nil
}

func checkRecords(_ records: [Record], _ exp: [String: Any?]) -> String? {
    let want = ((exp["equals"] ?? nil) as? [Value]) ?? []
    let all = Conformance.canon(records.map { $0 as [String: Value] })
    if records.count != want.count { return "\(records.count) records, want \(want.count): \(all)" }
    for (i, wv) in want.enumerated() {
        let r = records[i], w = wv as! [String: Value]
        for (k, v) in w {
            switch k {
            case "$present": for f in v as! [Value] where r[f as! String] == nil { return "record \(i) lacks \(f!): \(all)" }
            case "$absent": for f in v as! [Value] where r[f as! String] != nil { return "record \(i) has \(f!): \(all)" }
            default:
                guard let got = r[k] else { return "record \(i) lacks \(k): \(all)" }
                if Conformance.canon(got) != Conformance.canon(v) {
                    return "record \(i) \(k) = \(Conformance.canon(got)), want \(Conformance.canon(v)): \(all)"
                }
            }
        }
    }
    return nil
}

func settle(_ signature: () -> String, _ queueLength: () -> Int) async -> String? {
    let deadline = Date().addingTimeInterval(5)
    var last = "", stable = 0
    while Date() < deadline {
        let sig = signature()
        stable = sig == last ? stable + 1 : 0
        last = sig
        if stable >= 15 && queueLength() == 0 { return nil }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return "did not settle: queue, trace, live = \(last)"
}

// MARK: - dispatch scenarios

struct Harness {
    let sc: [String: Any?]
    let bb = fixtureBlackboard()
    let w: World
    let d: BlackboardQueueCVED

    init(_ sc: [String: Any?]) {
        self.sc = sc
        w = bb["fx_world"] as! World
        d = makeDispatch(sc["dispatch"] as! String, bb)
    }

    func records() -> [Record] { (bb[RECORDINGS_KEY] as? RecordingLog)?.snapshot ?? [] }

    func signature() -> String {
        "\(d.queueLength) \(w.snapshot().count) \(records().count) \(d.liveEvents) \((d as? SimClockCSBQCVED)?.scheduledEvents ?? 0)"
    }

    func step(_ st: [String: Any?]) async -> String? {
        await Conformance.jitter()
        switch st["op"] as? String {
        case "inject": d.enqueueAll(((st["items"] ?? nil) as! [Value]).compactMap { $0 as? [Value] })
        case "settle": return await settle(signature) { d.queueLength }
        case "release_latch": w.open("\((st["key"] ?? nil)!)")
        case "switch": d.dispatchSwitch = (st["on"] ?? nil) as! Bool
        case "clear_cs_waits": (d as? CSBQCVED)?.clearCsWaits(bb, key: (st["key"] ?? nil) as? String)
        case "cancel":
            let id = Int((st["event_id"] ?? nil) as! Double)
            (d as? SimClockCSBQCVED)?.cancel(id)
            (d as? WallClockRecordingDispatch)?.cancel(id)
        case "expect":
            if let e = (st["trace"] ?? nil) as? [String: Any?], let err = checkTrace(w.snapshot(), e) { return err }
            if let e = (st["records"] ?? nil) as? [String: Any?], let err = checkRecords(records(), e) { return err }
        case let op: return "unknown op \(op ?? "nil")"
        }
        return nil
    }

    func run() async -> String? {
        d.start()
        var err: String?
        for st in sc["steps"] as! [Any?] {
            if let e = await step(st as! [String: Any?]) { err = e; break }
        }
        w.openAll()
        (d as? CSBQCVED)?.clearCsWaits(bb)
        if let wall = d as? WallClockRecordingDispatch { for id in wall.runningRecordings { wall.cancel(id) } }
        d.stop()
        let d = self.d
        let stopped = await withTimeout(2) { await d.join() } != nil
        d.close()
        return err ?? (stopped ? nil : "dispatch did not stop")
    }
}

/// `core`: an EventDispatch with no queue; dispatch_direct calls its dispatch (trunk.md#eventdispatch).
struct CoreHarness {
    let sc: [String: Any?]
    let bb = fixtureBlackboard()
    let w: World
    let d: EventDispatch

    init(_ sc: [String: Any?]) {
        self.sc = sc
        w = bb["fx_world"] as! World
        d = EventDispatch(blackboard: bb, edId: "fx_dispatch")
        d.logger = Loggers.discard
    }

    func run() async -> String? {
        defer { w.openAll(); d.close() }
        for raw in sc["steps"] as! [Any?] {
            let st = raw as! [String: Any?]
            await Conformance.jitter()
            switch st["op"] as? String {
            case "dispatch_direct":
                let it = (st["item"] ?? nil) as! [Value]
                let type = bb[it[0] as! String] as! Event.Type
                do {
                    let ds = try type.deserialize(d, bb, Array(it.dropFirst()))
                    try d.dispatch(type.init(eventId: ds.eventId, blackboard: ds.blackboard), ds.args)
                } catch {}  // refused: the switch is off (not a failure of the step)
            case "settle":
                if let e = await settle({ "0 \(w.snapshot().count) \(d.liveEvents)" }, { 0 }) { return e }
            case "switch": d.dispatchSwitch = (st["on"] ?? nil) as! Bool
            case "expect":
                if let e = (st["trace"] ?? nil) as? [String: Any?], let err = checkTrace(w.snapshot(), e) { return err }
            case let op: return "unknown op \(op ?? "nil") for core"
            }
        }
        return nil
    }
}

// MARK: - composite semaphore unit scenarios

enum WaitResult: Sendable { case released(Value), failed(String) }

final class UnitHarness: @unchecked Sendable {
    let sc: [String: Any?]
    let cs: CompositeSemaphore
    var waiters: [String: Deferred<WaitResult>] = [:]

    init(_ sc: [String: Any?]) {
        self.sc = sc
        cs = CompositeSemaphore(((sc["keys"] ?? nil) as! [Value]).map { $0 as! String })
    }

    func op(_ st: [String: Any?]) async -> String? {
        switch st["op"] as? String {
        case "acquire":
            let id = (st["id"] ?? nil) as! String
            let registered = Deferred<Void>()
            let result = Deferred<WaitResult>()
            let cs = self.cs
            Task.detached {
                do { result.complete(.released(try await cs.acquire(id) { registered.complete(()) })) }
                catch { result.complete(.failed("\(error)")) }
            }
            _ = await withTimeout(5) {
                await withTaskGroup(of: Void.self) { g in
                    g.addTask { _ = try? await registered.wait() }
                    g.addTask { _ = try? await result.wait() }
                    await g.next(); g.cancelAll()
                }
            }
            let failed: Bool = { if case .failed = result.peek { return true }; return false }()
            if (st["expect_error"] ?? nil) as? Bool == true {
                if !failed { return "acquire \(id) should fail" }
            } else if failed {
                return "acquire \(id) failed: \(result.peek!)"
            } else if !registered.isCompleted {
                return "acquire \(id) did not register"
            } else {
                waiters[id] = result
            }
        case "release": await cs.release((st["key"] ?? nil) as! String, status: toValue(st["status"] ?? nil))
        case "add_left": await cs.addLeft((st["key"] ?? nil) as! String)
        case "clear_left": await cs.clearLeft((st["key"] ?? nil) as! String)
        case "forget": waiters[(st["id"] ?? nil) as! String] = nil
        case "repeat":
            for _ in 0..<Int((st["n"] ?? nil) as! Double) {
                for s in (st["steps"] ?? nil) as! [Value] {
                    if let e = await op(unitStep(s)) { return e }
                }
            }
        case "expect":
            for id in ((st["released"] ?? nil) as? [Value]) ?? [] {
                let w = waiters[id as! String]!
                _ = await withTimeout(0.2) { _ = try? await w.wait() }
                guard case .released(let status)? = w.peek else { return "\(id!) not released" }
                if st.keys.contains("status"), Conformance.canon(status) != Conformance.canon(st["status"] ?? nil) {
                    return "\(id!) status \(Conformance.canon(status)), want \(Conformance.canon(st["status"] ?? nil))"
                }
            }
            for id in ((st["waiting"] ?? nil) as? [Value]) ?? [] {
                let w = waiters[id as! String]!
                _ = await withTimeout(0.05) { _ = try? await w.wait() }
                if w.isCompleted { return "\(id!) released early" }
            }
        case let op: return "unknown op \(op ?? "nil")"
        }
        return nil
    }

    func run() async -> String? {
        defer { cs.releaseAll(nil) }  // unblock anything left waiting
        for st in sc["steps"] as! [Any?] {
            if let e = await op(st as! [String: Any?]) { return e }
        }
        return nil
    }
}

/// Nested steps (inside "repeat") arrive as Values: back to scenario fields.
func unitStep(_ v: Value) -> [String: Any?] { (v as! [String: Value]).mapValues { $0 as Any? } }

/// A scenario field as a queue-item Value.
func toValue(_ v: Any?) -> Value {
    switch v {
    case nil: return nil
    case let s as String: return s
    case let d as Double: return d
    case let b as Bool: return b
    default: return nil
    }
}
