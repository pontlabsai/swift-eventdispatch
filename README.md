# swift-eventdispatch

Swift implementation of [eventdispatch](https://github.com/pontlabsai/eventdispatch-spec).
Work runs as **Events**: each is constructed from a serialized queue item,
dispatched in its own task, and finished, and only an event's `finish`
decides what is dispatched next.

**eventdispatch spec v0.3.3: base, timed, sim, recording.** Every
profile is verified by the spec's own 59 conformance scenarios, including
under stress. The classes, their names, inheritance and hooks match the
reference, [python-eventdispatch](https://github.com/pontlabsai/python-eventdispatch),
and [kotlin-eventdispatch](https://github.com/pontlabsai/kotlin-eventdispatch),
with Swift spelling.

Swift 6 (strict concurrency), async/await. Platforms: iOS 15+, macOS 12+,
tvOS 15+, watchOS 8+, and Linux.

## Install

Swift Package Manager:

```swift
.package(url: "https://github.com/pontlabsai/swift-eventdispatch", from: "0.3.0"),
// target dependency:
.product(name: "EventDispatch", package: "swift-eventdispatch"),
```

Then `import EventDispatch`.

## Example

```swift
import EventDispatch

// Greet prints, then hands off to the next event.
final class Greet: CommonEvent, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ args: [Value]) async throws -> Value {
        print("hello, \(args[0]!)")
        return nil
    }

    override func finish(_ ed: EventDispatch, _ args: [Value]) async throws {
        (ed as! BlackboardQueueCVED).enqueue(item("Bye", args[0]))
    }
}

final class Bye: CommonEvent, @unchecked Sendable {
    override func finish(_ ed: EventDispatch, _ args: [Value]) async throws {
        print("bye, \(args[0]!)")
        (ed as! BlackboardQueueCVED).stop()
    }
}

let blackboard = Blackboard()  // the blackboard is the registry
blackboard["Greet"] = Greet.self
blackboard["Bye"] = Bye.self

let d = CSBQCVED(blackboard: blackboard, name: "main")
d.start()
// waits for a round of "a" and "b", then runs Greet
d.enqueue(item("CSWait", "a,b", "main", "Greet", "world"))
d.enqueue(item("CSRelease", "a,b", 0, 0))
await d.join()
```

(This example is a test: `Tests/EventDispatchTests/ReadmeExampleTests.swift`.)

## The trunk

Each class extends the one above it, and every level is usable on its own
and as a base to branch from (spec `trunk.md`). Every class is `open`.

| Class | Extends | Adds |
|---|---|---|
| `EventDispatch` | | `dispatch(event, args)` in its own task, then `dispatchFinish`; the switch; pooled ids |
| `BlackboardQueueCVED` | `EventDispatch` | `<name>_queue`, `<name>_cv`, `<name>_hb` on the blackboard; `run(blackboard)` drains the queue |
| `CSBQCVED` | `BlackboardQueueCVED` | `CSWait` / `CSRelease`: the composite-semaphore gate |
| `SimClockCSBQCVED` | `CSBQCVED` | a sim clock; `stepWorld`, `engineAttached`, `cancel`, `now` |
| `SimClockRecordingDispatch` | `SimClockCSBQCVED`, `RecordingMixin` | a record per completion, on the sim clock |
| `WallClockRecordingDispatch` | `CSBQCVED`, `RecordingMixin` | a record per completion, on the wall clock |

* **Blackboard.** It is shared by every dispatch on it, and holds:
  * the event types by name (`blackboard["Greet"] = Greet.self`);
  * each dispatch (`<name>_dispatch`) and its queue keys;
  * the CS state (`volatile`).
* **Item.** An `Item` is `[Value]`, i.e. `[name, arg1, ...]` as decoded from
  JSON; `item(name, args...)` builds one.
* **Event.** Subclass `CommonEvent`. It is constructed as
  `(eventId:blackboard:)`.
  * `class func deserialize(ed, blackboard, tokens)` is the reference's
    static `deserialize`; override it (as a class method) for other rules.
  * `dispatch(ed, args) async throws` does the work in its own task.
  * `finish(ed, args) async throws` runs when `dispatch` returns, and
    enqueues what comes next.
  * If `dispatch` throws, the event is released without `finish`. If
    `finish` throws, the error is logged and the dispatch carries on.
* **Run.** `run(blackboard)` waits while `idle`, then runs one cycle:
  * `priorCb` (returning false closes the gate);
  * `drain`, which calls `doDispatch(item)` for each item;
  * `postCb`;
  * `afterDrain(gateOpen)`.

  `start`, `stop`, `join` and `close` run it as a task. `enqueue` and
  `stop` are safe from any thread or actor.
* **Switch.** Setting `dispatchSwitch = false` refuses dispatches (their
  items are dropped) until the switch is turned back on.
* **CS.** `CSWait` holds a pending item until every one of its lefts has
  been released by `CSRelease`; `clearCsWaits(blackboard)` releases waits
  without their pending items.

* **TimerWait** (timed profile). `["TimerWait", seconds, key, <pending item...>]`
  waits on its own task, then enqueues its pending item.
  `blackboard["<key>_timer"]` is its `TimerState`, and `bail()` cancels it.

### Sim clock and recording

`SimClockCSBQCVED` runs events on a simulated clock that moves only when an
event completes:
* A `SimEvent`'s `dispatch` returns its duration.
* Its `finish` runs at completion time, in completion-time order, with ties
  in quote order.
* Override `stepWorld` (and `engineAttached`) to step an engine's world
  before each completion.

A `RecordingEvent` (override `runOutcome`, and optionally `onPreempt`) gets
a record per completion from `SimClockRecordingDispatch` or
`WallClockRecordingDispatch`, in `blackboard["recordings"]` (a
`RecordingLog`); `take(timeout:)` returns everything buffered. On the wall
clock, `cancel(id)` asks the event to stop (`waitPreempt`), and its
PREEMPTED record is written when it returns. A record's `event` is the
event's registry name, the name in its queue item, as the spec says.

### Branching

Subclass any level and override only the hooks you need:

```swift
final class Routed: BlackboardQueueCVED, @unchecked Sendable {
    override func doDispatch(_ bb: Blackboard, _ item: Item) async -> Bool {
        await super.doDispatch(bb, (item.first as? String) == "Alias" ? ["Greet"] + item.dropFirst() : item)
    }
}
```

## Conformance

```sh
git submodule update --init        # spec/ = eventdispatch-spec
swift test                         # every scenario of the implemented profiles
STRESS=25 SEED=1 swift test        # each scenario 25x with random delays at every hand-off
SPEC=/path/to/eventdispatch-spec swift test   # another spec checkout
```

The runner, `Tests/EventDispatchTests/Conformance.swift`, follows the
spec's `conformance/README.md`: it implements the fixture events, the
trunk branches, the settle rule, and the trace checks. On Linux without a
Swift toolchain:

```sh
docker run --rm -v "$PWD":/pkg -w /pkg swift:6.2 swift test
```

| Profile | Scenarios | Status |
|---|---|---|
| base: queue | 11 | ✅ all pass, also under stress |
| base: cs | 25 | ✅ all pass, also under stress |
| base: trunk | 6 | ✅ all pass, also under stress |
| timed | 1 | ✅ all pass, also under stress |
| sim | 8 | ✅ all pass, also under stress |
| recording | 8 | ✅ all pass, also under stress |

No divergences from the spec. The record's `event` field is the registry
name, a point on which the reference and the Kotlin port use the class
name (spec `DIVERGENCES.md`).

## License

Apache-2.0
