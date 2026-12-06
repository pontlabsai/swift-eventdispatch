import XCTest
import EventDispatch

// The README's example, compiled and run.

final class Greet: CommonEvent, @unchecked Sendable {
    override func dispatch(_ ed: EventDispatch, _ args: [Value]) async throws -> Value {
        ReadmeExampleTests.said.append("hello, \(args[0]!)")
        return nil
    }

    override func finish(_ ed: EventDispatch, _ args: [Value]) async throws {
        (ed as! BlackboardQueueCVED).enqueue(item("Bye", args[0]))
    }
}

final class Bye: CommonEvent, @unchecked Sendable {
    override func finish(_ ed: EventDispatch, _ args: [Value]) async throws {
        ReadmeExampleTests.said.append("bye, \(args[0]!)")
        (ed as! BlackboardQueueCVED).stop()
    }
}

final class ReadmeExampleTests: XCTestCase {
    final class Said: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ s: String) { lock.withLock { lines.append(s) } }
        var all: [String] { lock.withLock { lines } }
    }
    static let said = Said()

    func testReadmeExample() async {
        let blackboard = Blackboard()  // the blackboard is the registry
        blackboard["Greet"] = Greet.self
        blackboard["Bye"] = Bye.self

        let d = CSBQCVED(blackboard: blackboard, name: "main")
        d.start()
        // waits for a round of "a" and "b", then runs Greet
        d.enqueue(item("CSWait", "a,b", "main", "Greet", "world"))
        d.enqueue(item("CSRelease", "a,b", 0, 0))
        await d.join()

        XCTAssertEqual(Self.said.all, ["hello, world", "bye, world"])
    }
}
