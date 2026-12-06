import Foundation

/// The eventdispatch specification version implemented: 0.3.x implement spec 0.3.
public let SPEC_VERSION = "0.3"

/// A queue item argument: any JSON-like value (String, Int, Double, Bool,
/// nil, arrays, dictionaries) or anything else `Sendable`.
public typealias Value = (any Sendable)?

/// A queue item: `[name, arg1, arg2, ...]`, as decoded from JSON.
public typealias Item = [Value]

/// Builds an `Item`: `item("Greet", "world")`.
public func item(_ name: String, _ args: Value...) -> Item { [name] + args }

// MARK: - blackboard

/// The key/value store every dispatch and event on it shares (the
/// reference's blackboard dict). It is also the registry: event types are
/// kept under their names (`blackboard["Greet"] = Greet.self`), each
/// dispatch under `<name>_dispatch`, its queue under `<name>_queue`,
/// `<name>_cv` and `<name>_hb`, and the CS state under `volatile`.
/// Safe for concurrent use.
public final class Blackboard: @unchecked Sendable {
    private let lock = SyncLock()
    private var map: [String: Any] = [:]

    public init() {}

    public subscript(key: String) -> Any? {
        get { lock.locked { map[key] } }
        set { lock.locked { map[key] = newValue } }
    }

    public func contains(_ key: String) -> Bool { lock.locked { map[key] != nil } }

    @discardableResult
    public func remove(_ key: String) -> Any? { lock.locked { map.removeValue(forKey: key) } }

    /// Sets `key` to `create()` unless it is already set; returns the value.
    public func getOrPut<T>(_ key: String, _ create: () -> T) -> T {
        lock.locked {
            if let v = map[key] as? T { return v }
            let v = create()
            map[key] = v
            return v
        }
    }

    /// Replaces `key`'s value with `fn` of the old one (nil if unset),
    /// atomically; returns the new value. `fn` must not call back into
    /// the blackboard.
    @discardableResult
    public func update(_ key: String, _ fn: (Any?) -> Any?) -> Any? {
        lock.locked {
            let v = fn(map[key])
            map[key] = v
            return v
        }
    }
}

// MARK: - events

/// What `Event.deserialize` returns: the constructor arguments and the dispatch arguments.
public struct Deserialized: @unchecked Sendable {
    public let eventId: Int
    public let blackboard: Blackboard
    public let args: [Value]

    public init(eventId: Int, blackboard: Blackboard, args: [Value]) {
        self.eventId = eventId
        self.blackboard = blackboard
        self.args = args
    }
}

public struct EventDispatchError: Error, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// One unit of work (spec core.md#lifecycle): the reference's `Event`.
///
/// An event is constructed as `(eventId, blackboard)` from what its type's
/// `deserialize` returned; `dispatch` does the work in its own task, and
/// when it returns `finish` runs with the same arguments and decides what
/// happens next.
///
/// If `dispatch` throws, the event is released and `finish` is not called;
/// if `finish` throws, the error is logged and the dispatch carries on
/// (spec core.md#errors).
///
/// Register the class itself: `blackboard["Greet"] = Greet.self`.
open class Event: @unchecked Sendable {
    public let eventId: Int
    public let blackboard: Blackboard?

    private let stateLock = SyncLock()
    private weak var _ed: EventDispatch?
    private var _dispatchFailed = false
    private var _registryName: String?

    public required init(eventId: Int, blackboard: Blackboard?) {
        self.eventId = eventId
        self.blackboard = blackboard
    }

    /// The dispatch the event runs on; set when it is dispatched.
    public internal(set) var eventDispatch: EventDispatch? {
        get { stateLock.locked { _ed } }
        set { stateLock.locked { _ed = newValue } }
    }

    /// Set when `dispatch` threw: `finish` is then skipped.
    public internal(set) var dispatchFailed: Bool {
        get { stateLock.locked { _dispatchFailed } }
        set { stateLock.locked { _dispatchFailed = newValue } }
    }

    public func getId() -> Int { eventId }

    /// The name its queue item used (the registry name); set when it is made from an item.
    public internal(set) var registryName: String? {
        get { stateLock.locked { _registryName } }
        set { stateLock.locked { _registryName = newValue } }
    }

    /// The reference's static `deserialize(ed, blackboard, tokens)`: reserves
    /// an id and keeps every token as a dispatch argument; rejects an item
    /// with no tokens. Override (as a `class func`) for other rules.
    open class func deserialize(_ ed: EventDispatch, _ blackboard: Blackboard, _ tokens: [Value]) throws -> Deserialized {
        guard !tokens.isEmpty else { throw EventDispatchError("not enough tokens") }
        return Deserialized(eventId: ed.reserveEventId(), blackboard: blackboard, args: tokens)
    }

    /// The work. Its return value is the duration quote on a sim clock, ignored elsewhere.
    open func dispatch(_ ed: EventDispatch, _ args: [Value]) async throws -> Value { nil }

    /// Runs when `dispatch` returns; decides what is dispatched next.
    open func finish(_ ed: EventDispatch, _ args: [Value]) async throws {}
}

/// The reference's `CommonEvent`: an `Event` whose type takes at least one token.
open class CommonEvent: Event, @unchecked Sendable {}

/// The name an event's records carry: its registry name (spec
/// recording.md#records), else its class name.
public func eventName(of event: Event) -> String { event.registryName ?? String(describing: type(of: event)) }

// MARK: - logging and the stress seam

public enum LogLevel: Sendable { case debug, warn, error }

/// Where a dispatch reports failures.
public typealias Logger = @Sendable (LogLevel, String, (any Error)?) -> Void

public enum Loggers {
    /// Prints warnings and errors.
    public static let standard: Logger = { level, message, error in
        if level != .debug { print("eventdispatch \(level): \(message)" + (error.map { ": \($0)" } ?? "")) }
    }

    /// Logs nothing.
    public static let discard: Logger = { _, _, _ in }
}

/// The seam stress testing injects delays through: `hook` is called
/// wherever work moves between tasks -- an event's dispatch and finish, a
/// composite semaphore's acquire and release, the CS gate ("gate",
/// "gate.wait", "gate.open") and a CSWait's cleanup ("cswait.cleanup").
/// Delays there must never change an outcome. Leave it nil otherwise.
public enum Handoff {
    private static let lock = SyncLock()
    nonisolated(unsafe) private static var _hook: (@Sendable (String) async -> Void)?

    public static var hook: (@Sendable (String) async -> Void)? {
        get { lock.locked { _hook } }
        set { lock.locked { _hook = newValue } }
    }

    static func at(_ site: String) async {
        if let h = hook { await h(site) }
    }
}

// MARK: - the root of the trunk

/// The root level (spec trunk.md#eventdispatch): the reference's
/// `EventDispatch(blackboard, ed_id)`. `dispatch` starts the event in its
/// own task; when its dispatch returns, `dispatchFinish` calls finish
/// (unless dispatch failed) and releases the event id. While
/// `dispatchSwitch` is off, `dispatch` refuses (throws).
///
/// Every level is open: subclass it and override only the hooks you need.
open class EventDispatch: @unchecked Sendable {
    public let blackboard: Blackboard?
    public let edId: String?

    private let stateLock = SyncLock()
    private var _switch = true
    private var _logger: Logger = Loggers.standard

    private let registryLock = SyncLock()
    private var registry: [Int: Task<Void, Never>] = [:]
    private var closed = false
    private let idLock = SyncLock()
    private var idPool: [Int] = []
    private var idCount = 0

    public init(blackboard: Blackboard? = nil, edId: String? = nil) {
        self.blackboard = blackboard
        self.edId = edId
        if let blackboard, let edId { blackboard[edId] = self }  // register self
    }

    /// The dispatch switch (spec core.md#dispatch-switch).
    public var dispatchSwitch: Bool {
        get { stateLock.locked { _switch } }
        set { stateLock.locked { _switch = newValue } }
    }

    public var logger: Logger {
        get { stateLock.locked { _logger } }
        set { stateLock.locked { _logger = newValue } }
    }

    /// Events dispatched whose finish has not returned. Never blocks.
    public var liveEvents: Int { registryLock.locked { registry.count } }

    /// Ids of the live events.
    public var liveEventIds: [Int] { registryLock.locked { Array(registry.keys) } }

    /// Registers a live event (for levels that run finishes themselves).
    public func registerLive(_ eventId: Int, _ task: Task<Void, Never>) {
        registryLock.locked { registry[eventId] = task }
    }

    public func unregisterLive(_ eventId: Int) {
        _ = registryLock.locked { registry.removeValue(forKey: eventId) }
    }

    /// An id unique among live events; recycled.
    open func reserveEventId() -> Int {
        idLock.locked {
            if let id = idPool.popLast() { return id }
            defer { idCount += 1 }
            return idCount
        }
    }

    open func releaseEventId(_ eventId: Int) {
        idLock.locked { idPool.append(eventId) }
    }

    /// Runs `event`'s dispatch in its own task, then `dispatchFinish`.
    /// Throws while the switch is off.
    open func dispatch(_ event: Event, _ args: [Value]) throws {
        guard dispatchSwitch else { throw EventDispatchError("dispatch switch is off") }
        event.eventDispatch = self
        // Registered before the task can finish (and unregister itself).
        registryLock.locked {
            let task = Task.detached { [self] in
                await Handoff.at("dispatch")
                event.dispatchFailed = false
                do {
                    _ = try await event.dispatch(self, args)
                } catch {
                    event.dispatchFailed = true
                    if !(error is CancellationError) { self.logException("dispatch", event, error) }
                }
                await Handoff.at("finish")
                await self.dispatchFinish(event, args)
            }
            registry[event.getId()] = task
        }
    }

    /// Calls finish unless dispatch failed; then unregisters the event and releases its id.
    open func dispatchFinish(_ event: Event, _ args: [Value]) async {
        let id = event.getId()
        defer {
            unregisterLive(id)
            releaseEventId(id)
        }
        if event.dispatchFailed || Task.isCancelled { return }
        do {
            try await event.finish(self, args)
        } catch {
            logException("finish", event, error)
        }
    }

    /// Cancels every event still running.
    open func close() {
        let tasks = registryLock.locked { Array(registry.values) }
        for t in tasks { t.cancel() }
    }

    public func logException(_ stage: String, _ event: Event, _ error: any Error) {
        logger(.error, "\(edId ?? String(describing: type(of: self))): \(stage) \(eventName(of: event))@\(event.getId()) raised", error)
    }

    public func internalLog(_ message: String) {
        logger(.debug, "\(edId ?? String(describing: type(of: self))): \(message)", nil)
    }
}
