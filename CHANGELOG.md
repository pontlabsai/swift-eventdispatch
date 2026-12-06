# Changelog

## 0.3.0 (unreleased)

First release, implementing spec v0.3.3 with **every profile**: base
(queue, CS, trunk), timed, sim and recording. The whole trunk is here
(`EventDispatch` → `BlackboardQueueCVED` → `CSBQCVED` → `SimClockCSBQCVED`
→ `SimClockRecordingDispatch`, plus `WallClockRecordingDispatch`), with the
reference's names, hooks and inheritance, and `TimerWait`.

- Swift 6 strict concurrency; each event runs in its own `Task`, and
  hooks are `async`.
- Event types are registered as their classes
  (`blackboard["Greet"] = Greet.self`), and `deserialize` is a class
  method.
- Passes all 59 conformance scenarios of eventdispatch-spec 0.3.3, also
  in stress runs (25 repetitions each, with random delays at every
  hand-off).
- A record's `event` is the registry name, as the spec says.
